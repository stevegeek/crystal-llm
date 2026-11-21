# ported from lib/ruby_llm/mcp/stdio.rb @ ruby_llm 2.2.3
require "json"
require "./client"
require "./error"
require "./session_expired"
require "./transport"

module CrystalLLM
  class MCP
    # stdio. The server is a child process that reads one JSON-RPC message
    # per line on stdin and writes one per line on stdout. Reads never block
    # past the deadline, even on a partial line. It starts on the first
    # request, restarts after it exits, and handles one request at a time.
    # Its stderr is the parent's. A server that predates 2026-07-28 keeps its
    # session for the life of its process, so after a restart its requests
    # raise SessionExpired until the client initializes it again. The process
    # inherits only INHERITED_ENV from the application, and *env* adds to and
    # overrides those: a Hash, or a Proc that returns one, called each time
    # the process starts.
    #
    # Subscriptions share the channel, so each message that belongs to one
    # goes to the subscription's listener, and the server's own requests are
    # answered as they arrive.
    #
    # Divergences from ruby_llm:
    # - A fiber of its own reads the process's stdout and routes each
    #   message, where ruby_llm has whichever thread holds the lock read it.
    #   What reaches nobody, such as a notification while no request waits,
    #   is dropped, as in ruby_llm.
    # - Crystal's `Process` cannot start a child in a process group of its
    #   own, so stopping the server signals the server alone, as ruby_llm
    #   does on platforms without process groups. Processes it started and
    #   left behind are not stopped.
    #
    # :nodoc:
    class Stdio < Transport
      # Raised when the server's process exits or does not answer in time.
      #
      # :nodoc:
      class Unavailable < Error
      end

      SHUTDOWN_GRACE  =  2.0
      SHUTDOWN_CHECK  = 0.05
      CHECK_INTERVAL  =  0.5
      SUBSCRIPTION_ID = "io.modelcontextprotocol/subscriptionId"
      INHERITED_ENV   = %w[
        GEM_HOME GEM_PATH HOME LANG LC_ALL LC_CTYPE LOGNAME PATH SHELL TERM TMPDIR USER
        APPDATA COMSPEC HOMEDRIVE HOMEPATH LOCALAPPDATA PATHEXT PROCESSOR_ARCHITECTURE
        PROGRAMDATA PROGRAMFILES PROGRAMFILES(X86) PROGRAMW6432 SYSTEMDRIVE SYSTEMROOT
        TEMP TMP USERNAME USERPROFILE WINDIR
      ]

      # The environment of the server's process, or what returns it.
      alias Env = Hash(String, String) | Proc(Hash(String, String))

      # The messages of the subscription opened by request *id*, or with no
      # *id*, the changes a server that predates subscriptions announces.
      class Subscription
        getter id : JSON::Any?

        def initialize(@id : JSON::Any?)
          @messages = Deque(Message).new
          @lock = Mutex.new
          @arrived = Channel(Nil).new(1)
        end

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

        def push(message : Message) : Nil
          @lock.synchronize { @messages.push(message) }
          select
          when @arrived.send(nil)
          else
          end
        end

        def pop? : Message?
          @lock.synchronize { @messages.shift? }
        end

        def empty? : Bool
          @lock.synchronize { @messages.empty? }
        end

        # Waits up to *seconds* for a message to arrive.
        def wait(seconds : Float64) : Nil
          select
          when @arrived.receive
          when timeout(seconds.seconds)
          end
        end
      end

      # One run of the server: the process, its pipes, and what its stdout
      # reader routes to the request that waits.
      private class Run
        getter process : Process
        getter stdin : IO
        getter inbox = Channel(Message?).new(64)
        getter exited = Channel(Nil).new
        property? awaiting : Bool = false
        property? reading : Bool = true

        def initialize(@process : Process, @stdin : IO)
        end

        def alive? : Bool
          !@exited.closed?
        end

        # Waits up to *seconds* for the process to exit.
        def join(seconds : Float64) : Bool
          select
          when @exited.receive?
            true
          when timeout(seconds.seconds)
            !alive?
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
          run = write(message)
          @session = run.process if Support::JSONValue.string?(message["method"]?) == "initialize"
          await(run, message["id"]?, timeout || @timeout, on_notification)
        end
      end

      def notify(message : Message, *, version : String? = nil) : Nil
        @lock.synchronize { write(message) }
        nil
      end

      def cancel(notification : Message, *, version : String? = nil) : Nil
        notify(notification, version: version)
      end

      def listen(message : Message?, *, version : String? = nil, &on_message : Message ->) : Message?
        subscription = Subscription.new(message.try(&.["id"]?))
        process = @lock.synchronize { subscribe(subscription, message) }
        begin
          loop do
            while reply = subscription.pop?
              return reply if subscription.answer?(reply)

              on_message.call(reply)
            end
            raise Unavailable.new("#{name} exited") unless current_process.same?(process) && @run.try(&.alive?)

            Support::Cancellation.check
            subscription.wait(CHECK_INTERVAL) if subscription.empty?
          end
        ensure
          @subscriptions_lock.synchronize { @subscriptions.delete(subscription) }
        end
      end

      def close : Nil
        @lock.synchronize { stop }
      end

      private def current_process : Process?
        @run.try(&.process)
      end

      private def check_session(version : String?) : Nil
        return if version.nil? || version == Client::VERSION
        return if (run = @run) && run.alive? && run.process.same?(@session)

        raise SessionExpired.new("#{name} exited", session: @session)
      end

      private def subscribe(subscription : Subscription, message : Message?) : Process?
        raise Unavailable.new("#{name} exited") unless message || @run.try(&.alive?)

        @subscriptions_lock.synchronize { @subscriptions << subscription }
        write(message) if message
        current_process
      end

      private def await(run : Run, id : JSON::Any?, timeout : Float64, on_notification : Proc(Message, Nil)) : Message
        deadline = Time.instant + timeout.seconds
        run.awaiting = true
        begin
          loop do
            reply = read(run, deadline)
            return reply if reply["id"]? == id && !reply.has_key?("method")

            on_notification.call(reply) if reply.has_key?("method")
          end
        ensure
          run.awaiting = false
        end
      end

      private def read(run : Run, deadline : Time::Instant) : Message
        loop do
          remaining = deadline - Time.instant
          raise Unavailable.new("#{name} did not answer in time") unless remaining.positive?

          Support::Cancellation.check
          select
          when message = run.inbox.receive?
            return message if message
            exited
          when timeout({remaining, CHECK_INTERVAL.seconds}.min)
          end
        end
      end

      private def write(message : Message) : Run
        run = @run
        run = start unless run && run.alive?
        begin
          @write_lock.synchronize do
            run.stdin.puts(message.to_json)
            run.stdin.flush
          end
        rescue IO::Error
          stop
          raise Unavailable.new("#{name} exited")
        end
        run
      end

      private def exited : NoReturn
        stop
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
        elsif run.awaiting?
          run.inbox.send(message)
        end
      end

      private def answer(run : Run, request : Message) : Nil
        @write_lock.synchronize do
          run.stdin.puts(Client.reply(request).to_json)
          run.stdin.flush
        end
      rescue IO::Error
        nil
      end

      private def parse(line : String) : Message?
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
        process = Process.new(@command.first, @command[1..], env: env, clear_env: true, input: :pipe,
          output: :pipe, error: :inherit, chdir: @directory)
        run = Run.new(process, process.input)
        output = process.output
        spawn(name: "crystal_llm-mcp-stdio") { read_output(run, output) }
        spawn(name: "crystal_llm-mcp-stdio-wait") do
          process.wait
          run.exited.close
        end
        @run = run
      end

      # Reads the process's stdout until it closes. A line the process left
      # unfinished when it exited is dropped.
      private def read_output(run : Run, output : IO) : Nil
        while line = output.gets(chomp: false)
          break unless line.ends_with?('\n')

          route(run, line)
        end
      rescue IO::Error
        nil
      ensure
        run.reading = false
        run.inbox.close
      end

      private def environment : Hash(String, String)
        variables = @env
        variables.is_a?(Proc) ? variables.call : variables
      end

      private def stop : Nil
        run = @run || return
        @run = nil
        close_quietly(run.stdin)
        close_quietly(run.process.output)
        exited = run.join(SHUTDOWN_GRACE)
        terminate(run) unless exited
      end

      private def close_quietly(io : IO) : Nil
        io.close unless io.closed?
      rescue IO::Error
        nil
      end

      private def terminate(run : Run) : Nil
        signal(run, Signal::TERM)
        signal(run, Signal::KILL) unless run.join(SHUTDOWN_GRACE)
      end

      private def signal(run : Run, signal : Signal) : Nil
        run.process.signal(signal)
      rescue RuntimeError
        nil
      end

      private def name : String
        File.basename(@command.first? || "")
      end
    end
  end
end
