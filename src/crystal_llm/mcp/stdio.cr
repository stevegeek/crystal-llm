# ported from lib/ruby_llm/mcp/stdio.rb @ ruby_llm 2.3.0
require "json"
require "./client"
require "./error"
require "./process_group"
require "./session_expired"
require "./transport"

module CrystalLLM
  class MCP
    # stdio. The server is a child process that reads one JSON-RPC message
    # per line on stdin and writes one per line on stdout. Reads and writes
    # never block past the deadline, even on a partial line. A message written
    # only in part ends the process. It starts on the first request, restarts
    # after it exits, and handles one request at a time. Its stderr is the
    # parent's. A server that predates 2026-07-28 keeps its session for the
    # life of its process, so after a restart its requests raise
    # SessionExpired until the client initializes it again. The process
    # inherits only INHERITED_ENV from the application, and *env* adds to and
    # overrides those: a Hash, or a Proc that returns one, called each time
    # the process starts. Where the platform has process groups the server
    # leads its own, so stopping it reaches the processes it started. Windows
    # has none, so a server still running after the grace period is killed
    # there.
    #
    # Subscriptions share the channel, so each message that belongs to one
    # goes to the subscription's listener, and the server's own requests are
    # answered as they arrive.
    #
    # Divergences from ruby_llm:
    # - A fiber of its own reads the process's stdout and routes each
    #   message, where ruby_llm has whichever thread holds the lock read it.
    #   It keeps reading while a request is written. What reaches nobody, such
    #   as a notification while no request waits, is dropped, as in ruby_llm.
    # - `Open3.popen2` runs a lone command line itself: split into words, or
    #   with a shell when it needs one. Here `spawn_command` does.
    # - The JRuby and Windows path rules of `spawn_command` are left out.
    #
    # :nodoc:
    class Stdio < Transport
      # Raised when the server's process does not start, exits, or does not
      # answer in time.
      #
      # :nodoc:
      class Unavailable < Error
      end

      SHUTDOWN_GRACE =  2.0
      SHUTDOWN_CHECK = 0.05
      CHECK_INTERVAL =  0.5
      WRITE_CHECK    =  0.1
      # A pipe takes a write of this size whole or not at all.
      WRITE_SIZE = 512
      # What makes `Open3.popen2` hand a command line to the shell.
      SHELL_SYNTAX    = /[*?{}\[\]<>()~&|\\$;'`"\n#=%]/
      SUBSCRIPTION_ID = "io.modelcontextprotocol/subscriptionId"
      INHERITED_ENV   = %w[
        GEM_HOME GEM_PATH HOME LANG LC_ALL LC_CTYPE LOGNAME PATH SHELL TERM TMPDIR USER
        APPDATA COMSPEC HOMEDRIVE HOMEPATH LOCALAPPDATA PATHEXT PROCESSOR_ARCHITECTURE
        PROGRAMDATA PROGRAMFILES PROGRAMFILES(X86) PROGRAMW6432 SYSTEMDRIVE SYSTEMROOT
        TEMP TMP USERNAME USERPROFILE WINDIR
      ]

      # The environment of the server's process, or what returns it.
      alias Env = Hash(String, String) | Proc(Hash(String, String))

      # Messages for one reader, as many as arrive.
      private class Mailbox
        def initialize
          @messages = Deque(Message).new
          @lock = Mutex.new
          @arrived = Channel(Nil).new(1)
        end

        def push(message : Message) : Nil
          @lock.synchronize { @messages.push(message) }
          wake
        end

        def pop? : Message?
          @lock.synchronize { @messages.shift? }
        end

        def clear : Nil
          @lock.synchronize { @messages.clear }
        end

        def wake : Nil
          select
          when @arrived.send(nil)
          else
          end
        end

        # Waits up to *seconds* for a message to arrive.
        def wait(seconds : Float64) : Nil
          select
          when @arrived.receive
          when timeout(seconds.seconds)
          end
        end
      end

      # The messages of the subscription opened by request *id*, or with no
      # *id*, the changes a server that predates subscriptions announces.
      class Subscription
        getter id : JSON::Any?
        @messages : Mailbox

        def initialize(@id : JSON::Any?)
          @messages = Mailbox.new
        end

        delegate push, pop?, wait, wake, to: @messages

        def claims?(message : Message) : Bool
          if id.nil?
            return !message.has_key?("id") && Client::CHANGES.includes?(Support::JSONValue.string?(message["method"]?))
          end

          params = Support::JSONValue.hash?(message["params"]?) || {} of String => JSON::Any
          Support::JSONValue.dig?(params, "_meta", SUBSCRIPTION_ID) == id || answer?(message) ||
            (Support::JSONValue.string?(message["method"]?) == "notifications/cancelled" &&
              params["requestId"]? == id)
        end

        def answer?(message : Message) : Bool
          !id.nil? && message["id"]? == id && !message.has_key?("method")
        end
      end

      # One run of the server: the process, its pipes, and what its stdout
      # reader routes to the request that waits.
      private class Run
        getter process : Process
        getter stdin : IO::FileDescriptor
        getter stdout : IO::FileDescriptor
        getter inbox = Mailbox.new
        getter exited = Channel(Nil).new

        # When the request that waits gives up, or nil while none does.
        property deadline : Time::Instant? = nil

        # Whether the server's stdout is open.
        property? reading : Bool = true
        property? stopped : Bool = false

        def initialize(@process : Process, @stdin : IO::FileDescriptor, @stdout : IO::FileDescriptor)
        end

        def alive? : Bool
          !@exited.closed? && !stopped?
        end

        # Waits up to *seconds* for the process to exit.
        def join(seconds : Float64) : Bool
          select
          when @exited.receive?
            true
          when timeout(seconds.seconds)
            @exited.closed?
          end
        end
      end

      # The session of a server that predates 2026-07-28: the process it was
      # initialized in, or nil.
      getter session : Process?

      @command : Array(String)
      @env : Env
      @directory : String?
      @timeout : Float64
      @lock : Mutex
      @write_lock : Mutex
      @subscriptions_lock : Mutex
      @subscriptions : Array(Subscription)
      @run : Run? = nil

      def initialize(command : Array(String) | String, *, env : Env = {} of String => String,
                     directory : String | Path | Nil = nil, timeout : Float64? = nil,
                     config : Configuration = CrystalLLM.config)
        @command = command.is_a?(String) ? [command] : command.map(&.to_s)
        @env = env
        @directory = directory.try(&.to_s)
        @timeout = (timeout || config.request_timeout).to_f64
        @lock = Mutex.new
        @write_lock = Mutex.new
        @subscriptions_lock = Mutex.new
        @subscriptions = [] of Subscription
        @session = nil
      end

      def request(message : Message, *, version : String? = nil, timeout : Float64? = nil,
                  headers : Hash(String, String) = {} of String => String, &on_notification : Message ->) : Message
        @lock.synchronize do
          check_session(version)
          run = running
          deadline = Time.instant + (timeout || @timeout).seconds
          run.deadline = deadline
          begin
            write(run, message, deadline)
            @session = run.process if Support::JSONValue.string?(message["method"]?) == "initialize"
            await(run, message["id"]?, deadline, on_notification)
          ensure
            run.deadline = nil
            run.inbox.clear
          end
        end
      end

      def notify(message : Message, *, version : String? = nil) : Nil
        @lock.synchronize { write(running, message) }
        nil
      end

      def cancel(notification : Message, *, version : String? = nil) : Nil
        @lock.synchronize do
          run = @run
          next unless run && run.alive?

          Support::Cancellation.watch(nil) { write(run, notification, Time.instant + SHUTDOWN_GRACE.seconds) }
        end
      rescue Unavailable
        nil
      end

      def listen(message : Message?, *, version : String? = nil, &on_message : Message ->) : Message?
        subscription = Subscription.new(message.try(&.["id"]?))
        process = @lock.synchronize { subscribe(subscription, message) }
        begin
          loop do
            # Read first whether more can come, so nothing that arrives between
            # the two is lost.
            listening = listening?(process)
            while reply = subscription.pop?
              return reply if subscription.answer?(reply)

              on_message.call(reply)
            end
            raise Unavailable.new("#{name} exited") unless listening

            Support::Cancellation.check
            subscription.wait(CHECK_INTERVAL)
          end
        ensure
          @subscriptions_lock.synchronize { @subscriptions.delete(subscription) }
        end
      end

      def close : Nil
        @lock.synchronize { stop }
      end

      private def listening?(process : Process?) : Bool
        run = @run
        !run.nil? && run.process.same?(process) && run.alive? && run.reading?
      end

      private def running : Run
        run = @run
        run && run.alive? ? run : start
      end

      private def check_session(version : String?) : Nil
        return if version.nil? || version == Client::VERSION
        return if (run = @run) && run.alive? && run.process.same?(@session)

        raise SessionExpired.new("#{name} exited", session: @session)
      end

      private def subscribe(subscription : Subscription, message : Message?) : Process?
        raise Unavailable.new("#{name} exited") unless message || @run.try(&.alive?)

        @subscriptions_lock.synchronize { @subscriptions << subscription }
        write(running, message) if message
        @run.try(&.process)
      end

      private def await(run : Run, id : JSON::Any?, deadline : Time::Instant,
                        on_notification : Proc(Message, Nil)) : Message
        loop do
          reply = read(run, deadline)
          return reply if reply["id"]? == id && !reply.has_key?("method")

          on_notification.call(reply) if reply.has_key?("method")
        end
      end

      private def read(run : Run, deadline : Time::Instant) : Message
        loop do
          # Read first whether more can come, so nothing that arrives between
          # the two is lost.
          reading = run.reading?
          if message = run.inbox.pop?
            return message
          end
          exited(run) unless reading

          run.inbox.wait(remaining_wait(deadline))
        end
      end

      private def remaining_wait(deadline : Time::Instant) : Float64
        remaining = (deadline - Time.instant).total_seconds
        raise Unavailable.new("#{name} did not answer in time") unless remaining.positive?

        Support::Cancellation.check
        {remaining, CHECK_INTERVAL}.min
      end

      private def write(run : Run, message : Message, deadline : Time::Instant = Time.instant + @timeout.seconds) : Nil
        @write_lock.synchronize { write_line(run, "#{message.to_json}\n".to_slice) { deadline } }
      end

      # Yields for the deadline, which a reply to the server takes from the
      # request that waits. A pipe takes each piece whole or not at all, so a
      # wait that ends never leaves a piece half written.
      private def write_line(run : Run, line : Bytes, & : -> Time::Instant) : Nil
        written = 0
        while written < line.size
          remaining_wait(yield) if written.positive?
          begin
            exited(run) unless run.reading?
            size = {WRITE_SIZE, line.size - written}.min
            run.stdin.write_timeout = WRITE_CHECK.seconds
            run.stdin.write(line[written, size])
            written += size
          rescue IO::TimeoutError
            remaining_wait(yield)
          rescue IO::Error
            exited(run)
          end
        end
      ensure
        stop(run) if written && written.positive? && written < line.size
      end

      private def exited(run : Run) : NoReturn
        stop(run)
        raise Unavailable.new("#{name} exited")
      end

      # Routes what the server writes: a subscription's messages to it, the
      # server's requests to their answer, and the rest to the request that
      # waits, if one does.
      private def route(run : Run, line : String) : Nil
        message = parse(line) || return
        subscription = @subscriptions_lock.synchronize { @subscriptions.find(&.claims?(message)) }
        if subscription
          subscription.push(message)
        elsif message.has_key?("method") && message.has_key?("id")
          answer(run, message)
        elsif run.deadline
          run.inbox.push(message)
        end
      end

      # A server that stops reading holds up its answers no longer than the
      # request that waits.
      private def answer(run : Run, request : Message) : Nil
        limit = Time.instant + @timeout.seconds
        reply = "#{Client.reply(request).to_json}\n".to_slice
        @write_lock.synchronize { write_line(run, reply) { run.deadline || limit } }
      rescue Unavailable
        nil
      end

      private def parse(line : String) : Message?
        line = line.scrub
        return if line.strip.empty?

        JSON.parse(line).as_h?
      rescue JSON::ParseException
        CrystalLLM.logger.debug { "#{name} wrote a line that is not JSON" }
        nil
      end

      private def start : Run
        env = {} of String => String
        INHERITED_ENV.each { |key| ENV[key]?.try { |value| env[key] = value } }
        env.merge!(environment)
        process, stdin, stdout = spawn_process(env)
        run = Run.new(process, stdin, stdout)
        spawn(name: "crystal_llm-mcp-stdio") { read_output(run) }
        spawn(name: "crystal_llm-mcp-stdio-wait") do
          process.wait
          run.exited.close
        end
        @run = run
      end

      private def spawn_process(env : Hash(String, String)) : {Process, IO::FileDescriptor, IO::FileDescriptor}
        directory = @directory
        if directory && !Dir.exists?(directory)
          raise File::NotFoundError.from_os_error("No such directory", Errno::ENOENT, file: directory)
        end

        program, arguments = spawn_command
        {% if flag?(:unix) %}
          ProcessGroup.start(program, arguments, env, directory)
        {% else %}
          process = Process.new(program, arguments[1..], env: env, clear_env: true, input: :pipe, output: :pipe,
            error: :inherit, chdir: directory)
          process.input.sync = true
          {process, process.input, process.output}
        {% end %}
      rescue error : File::Error
        reason = error.os_error.try { |os_error| os_error.as?(Errno).try(&.message) } || error.message
        raise Unavailable.new("#{name} could not start: #{reason}")
      end

      # The program to start and its argument list, the first of which is the
      # name it is called by. A lone command with spaces is the path of a file
      # when there is one, and a command line otherwise.
      private def spawn_command : {String, Array(String)}
        command = @command.first? || ""
        return {command, @command} unless @command.size == 1

        if command.to_slice.any? { |byte| byte.unsafe_chr.ascii_whitespace? }
          path = executable_path(command)
          return {path, [command]} if File.file?(path)
        end
        return {"/bin/sh", ["sh", "-c", command]} if command.scrub.matches?(SHELL_SYNTAX)

        words = command.split
        words.empty? ? {command, [command]} : {words.first, words}
      end

      private def executable_path(path : String) : String
        return path if path.starts_with?('/')

        path = File.join(@directory || "", path) if @directory
        path.starts_with?('/') ? path : File.join(Dir.current, path)
      end

      # Reads the process's stdout until it closes. A line the process left
      # unfinished when it exited is dropped.
      private def read_output(run : Run) : Nil
        while line = run.stdout.gets(chomp: false)
          break unless line.ends_with?('\n')

          route(run, line)
        end
      rescue IO::Error
        nil
      ensure
        run.reading = false
        run.inbox.wake
        @subscriptions_lock.synchronize { @subscriptions.each(&.wake) }
      end

      private def environment : Hash(String, String)
        variables = @env
        variables.is_a?(Proc) ? variables.call : variables
      end

      private def stop(run : Run? = @run) : Nil
        return unless run

        @run = nil if @run.same?(run)
        return if run.stopped?

        run.stopped = true
        close_quietly(run.stdin)
        close_quietly(run.stdout)
        exited = run.join(SHUTDOWN_GRACE)
        {% if flag?(:unix) %}
          terminate(run)
        {% else %}
          run.process.terminate(graceful: false) unless exited
        {% end %}
      end

      private def close_quietly(io : IO) : Nil
        io.close unless io.closed?
      rescue IO::Error
        nil
      end

      {% if flag?(:unix) %}
        # Stops what is left of the group the server leads.
        private def terminate(run : Run) : Nil
          return unless ProcessGroup.signal(run.process, Signal::TERM)

          deadline = Time.instant + SHUTDOWN_GRACE.seconds
          while Time.instant < deadline
            return unless ProcessGroup.signal(run.process, nil)

            sleep SHUTDOWN_CHECK.seconds
          end
          ProcessGroup.signal(run.process, Signal::KILL)
        end
      {% end %}

      private def name : String
        File.basename(@command.first? || "")
      end
    end
  end
end
