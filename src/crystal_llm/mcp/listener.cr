# ported from lib/ruby_llm/mcp/listener.rb @ ruby_llm 2.3.0
require "json"
require "./client"
require "./error"

module CrystalLLM
  class MCP
    # Keeps a subscription to a server's changes open in a fiber of its own,
    # so the notifications reach the MCP while chats and requests go on.
    # `start` returns once the server acknowledges the subscription. `listen`
    # keeps it open in the caller's fiber instead, and returns when the server
    # ends the subscription for good. When a stream ends, the listener
    # subscribes again after a delay that starts at a second and doubles up to
    # a minute, and gives up when the server agrees to send nothing or does
    # not know the method. Changes made in between are lost, so once the
    # server acknowledges again, the *resumed* Proc receives what the listener
    # listens to, one list, resource or task at a time, so one that fails does
    # not keep the rest from catching up.
    #
    # Stopping ends the subscription. A callback that is running finishes
    # first, and none runs after. A listener in the caller stops only from
    # there: after the callback that stopped it, or when the caller unwinds.
    # The listener's fiber reports no progress to a chat that started it,
    # attributes no usage to its owner, and belongs to no workflow.
    #
    # Divergences:
    # - ruby_llm listens in a thread or in an Async task. Fibers are Crystal's
    #   only concurrency, so "fibers" is the one mode, `true` names it, and
    #   it needs no reactor around it.
    # - ruby_llm stops the listener by raising CancelledError in its thread. A
    #   Crystal fiber can't be raised into, so a stop marks the run stopped,
    #   which its cancellation checkpoint then raises, and closes what the
    #   transport reads for it (`Client#interrupt`).
    # - There is no Rails executor and no fork to follow.
    #
    # :nodoc:
    class Listener
      alias Message = Transport::Message

      RETRY_DELAY     =  1.0
      MAX_RETRY_DELAY = 60.0
      STOP_TIMEOUT    =  5.0
      MODES           = %w[fibers]

      # Returns the subscriptions/listen filter for the lists a server with
      # *capabilities* announces changes to, *resources* as URIs or
      # MCP::Resource objects, and *tasks* as MCP::Task objects or IDs.
      def self.filter(capabilities : JSON::Any?, resources, tasks) : Message
        changes = {} of String => JSON::Any
        %w[tools prompts resources].each do |list|
          announced = Support::JSONValue.dig?(capabilities, list, "listChanged")
          changes["#{list}ListChanged"] = JSON::Any.new(true) if Support::JSONValue.truthy?(announced)
        end
        uris = resources.map { |resource| resource.is_a?(Resource) ? resource.uri.to_s : resource.to_s }.to_a
        ids = tasks.map { |task| task.is_a?(Task) ? task.id.to_s : task.to_s }.to_a
        changes["resourceSubscriptions"] = Support::JSONValue.from(uris) unless uris.empty?
        changes["taskIds"] = Support::JSONValue.from(ids) unless ids.empty?
        changes
      end

      # Returns the mode *concurrency* names: `true` or "fibers" for a fiber,
      # and `false` for the caller.
      def self.concurrency(concurrency : Bool | String | Symbol) : String | Bool
        return false if concurrency == false

        mode = concurrency == true ? MODES.first : concurrency.to_s
        return mode if MODES.includes?(mode)

        raise ArgumentError.new("Unknown listen concurrency: #{concurrency.inspect}. " \
                                "Available modes: #{MODES.join(", ")}, false")
      end

      # One subscription's run, in its own fiber or in the caller's.
      private class Run
        getter changes : Message
        getter? inline : Bool
        getter finished = Channel(Nil).new
        property? stopped : Bool = false
        property! fiber : Fiber

        def initialize(@changes : Message, *, @inline : Bool = false)
        end

        def alive? : Bool
          !finished.closed?
        end

        def running? : Bool
          alive? && !stopped?
        end
      end

      # What `start` or `listen` received, which the MCP gives each change to.
      getter heard : Proc(Change, Nil)?

      @client : Client
      @name : String
      @timeout : Float64
      @resumed : Proc(Message, Nil)?
      @on_notification : Proc(Message, Nil)
      @control : Mutex
      @acknowledged : Channel(Nil)
      @options : HTTP::Options? = nil
      @run : Run? = nil
      @caller : Run? = nil
      @state : Message | Exception | Nil = nil

      def initialize(@client : Client, *, @name : String, @timeout : Float64,
                     @resumed : Proc(Message, Nil)? = nil, &on_notification : Message ->)
        @on_notification = on_notification
        @control = Mutex.new
        @acknowledged = Channel(Nil).new(1)
      end

      # Listens for *changes*, a subscriptions/listen filter, instead of
      # whatever the listener heard before, and keeps *heard* for the MCP.
      # Returns the changes the server agreed to send, or nil when there is
      # nothing to listen for. Raises Error when the server will not send
      # updates for a resource or task among them.
      def start(changes : Message, options : HTTP::Options? = nil, *, heard : Proc(Change, Nil)? = nil) : Message?
        @control.synchronize do
          state = @state
          run = @run
          if run && run.running? && !run.inline? && changes == run.changes && state.is_a?(Message) &&
             same_sign_in?(options) && !refuse(run, state)
            @heard = heard
            next state
          end

          replace(heard, options)
          changes.empty? ? nil : launch(changes)
        end
      end

      def stop : Nil
        @control.synchronize { halt }
      end

      # Listens for *changes* where it is called, instead of whatever the
      # listener heard before, until the server agrees to send nothing or does
      # not know the method, or a callback stops the listener. Raises as
      # `start` does, and what kept the server from acknowledging. Nothing but
      # the caller can interrupt its wait, so unlike `start` it waits for the
      # acknowledgment as long as the transport does.
      def listen(changes : Message, options : HTTP::Options? = nil, *, heard : Proc(Change, Nil)? = nil) : Nil
        run = @control.synchronize do
          replace(heard, options)
          changes.empty? ? nil : install(changes)
        end
        return unless run

        begin
          here(run)
        ensure
          @control.synchronize { release(run) }
        end
      end

      private def install(changes : Message) : Run
        run = Run.new(changes, inline: true)
        run.fiber = Fiber.current
        @state = nil
        @caller = @run = run
      end

      private def same_sign_in?(options : HTTP::Options?) : Bool
        grant_id(@options) == grant_id(options) && current_sign_in?
      end

      private def grant_id(options : HTTP::Options?) : String?
        options.try(&.authorization).try(&.grant_id)
      end

      private def current_sign_in? : Bool
        authorization = @options.try(&.authorization)
        authorization.nil? || authorization.current?
      end

      private def replace(heard : Proc(Change, Nil)?, options : HTTP::Options?) : Nil
        raise Error.new("#{@name} listens in its caller: end that listen first") if @caller

        halt
        @options = options
        @heard = heard
      end

      private def launch(changes : Message) : Message?
        run = Run.new(changes)
        @run = run
        @state = nil
        clear_acknowledgment
        run.fiber = spawn(name: "crystal_llm-mcp-listener") do
          checkpoint = Proc(Nil).new { raise CancelledError.new if run.stopped? }
          begin
            Support::Cancellation.watch(checkpoint) do
              Support::Instrumentation.with_workflow(nil) do
                Support::ProgressReporter.listen(nil) { Accounting::Usage.with_owner(nil) { run(run) } }
              end
            end
          ensure
            run.finished.close
          end
        end
        listened = nil.as(Message?) # ameba:disable Lint/UselessAssign
        begin
          listened = acknowledgment
        ensure
          halt if @run && !listened
        end
      end

      private def release(run : Run) : Nil
        run.finished.close
        @run = nil if @run.same?(run)
        @caller = nil
      end

      private def here(run : Run) : Nil
        begin
          cycle(run)
        rescue error : CancelledError
          raise error unless @state.is_a?(Exception) || run.stopped?
        end
        state = @state
        raise state if state.is_a?(Exception)
      end

      private def acknowledgment : Message?
        settled = settle_within(@timeout)
        state = @state
        return state if state.is_a?(Message)

        settled ? finish : halt
        raise state if state.is_a?(Exception)

        raise Error.new("#{@name} did not acknowledge the subscription")
      end

      private def settle_within(timeout : Float64) : Bool
        deadline = Time.instant + timeout.seconds
        until @state
          Support::Cancellation.check
          remaining = deadline - Time.instant
          return false unless remaining.positive?

          select
          when @acknowledged.receive
          when timeout({remaining, Support::Cancellation::CHECK_INTERVAL.seconds}.min)
          end
        end
        true
      end

      private def run(run : Run) : Nil
        cycle(run)
      rescue CancelledError
        nil
      end

      private def cycle(run : Run) : Nil
        delay = RETRY_DELAY
        loop do
          opened = Time.instant
          ending = subscribe(run)
          break if run.stopped?
          break unless again?(ending) && current_sign_in?

          delay = RETRY_DELAY if (Time.instant - opened).total_seconds >= MAX_RETRY_DELAY
          pause(delay * (1 + rand) / 2, ending)
          break unless current_sign_in?

          delay = {delay * 2, MAX_RETRY_DELAY}.min
        end
      end

      private def pause(seconds : Float64, ending : Exception?) : Nil
        reason = ending ? "stopped sending changes: #{ending.message}" : "ended the subscription"
        CrystalLLM.logger.warn { "#{@name} #{reason}; listening again in #{seconds.round(1)}s" }
        Support::Cancellation.pause(seconds)
      end

      private def subscribe(run : Run) : Exception?
        @client.listen(run.changes, @options) do |notification|
          raise CancelledError.new if run.stopped?

          receive(run, notification)
          raise CancelledError.new if run.stopped?
        end
        nil
      rescue error : CancelledError
        raise error
      rescue error : Exception
        error
      end

      private def receive(run : Run, notification : Message) : Nil
        acknowledged = Support::JSONValue.string?(notification["method"]?) == Client::ACKNOWLEDGED
        listened = Support::JSONValue.hash?(Support::JSONValue.dig?(notification, "params", "notifications")) ||
                   {} of String => JSON::Any
        resumed = @resumed if acknowledged && @state.is_a?(Message)
        dispatch(run, @on_notification, notification)
        if resumed
          each_listened(listened) { |one| dispatch(run, resumed, one) unless run.stopped? }
        end
        acknowledge(run, listened) if acknowledged
      end

      private def each_listened(listened : Message, & : Message ->) : Nil
        listened.each do |kind, heard|
          if items = heard.as_a?
            items.each { |item| yield({kind => JSON::Any.new([item])}) }
          else
            yield({kind => heard})
          end
        end
      end

      private def acknowledge(run : Run, listened : Message) : Nil
        refusal = refuse(run, listened) unless @state.is_a?(Message)
        settle(refusal || listened)
        raise CancelledError.new if refusal
      end

      private def refuse(run : Run, listened : Message) : Error?
        missing = %w[resourceSubscriptions taskIds].flat_map do |kind|
          Support::JSONValue.strings(run.changes[kind]?) - Support::JSONValue.strings(listened[kind]?)
        end
        Error.new("#{@name} does not send updates for #{missing.join(", ")}") unless missing.empty?
      end

      # A callback runs to its end: stopping the listener does not cut it
      # short. In the caller's fiber, what cancels the caller still does.
      private def dispatch(run : Run, callback : Proc(Message, Nil), argument : Message) : Nil
        return callback.call(argument) if run.inline?

        Support::Cancellation.watch(nil) { callback.call(argument) }
      rescue error : Exception
        raise error if run.inline? && error.is_a?(CancelledError)

        CrystalLLM.logger.error { "#{@name} after_change callback failed: #{error.class}: #{error.message}" }
      end

      private def again?(ending : Exception?) : Bool
        unless @state.is_a?(Message)
          settle(ending || Error.new("#{@name} ended the subscription before acknowledging it"))
          return false
        end

        state = @state.as(Message)
        !state.empty? && !(ending.is_a?(Error) && ending.code == Client::METHOD_NOT_FOUND)
      end

      private def settle(state : Message | Exception) : Nil
        @state = state
        select
        when @acknowledged.send(nil)
        else
        end
      end

      private def clear_acknowledgment : Nil
        select
        when @acknowledged.receive
        else
        end
      end

      private def halt : Nil
        run = @run
        return @run = nil unless run && run.alive?

        if run.inline? && run.fiber != Fiber.current
          raise Error.new("#{@name} listens in its caller: stop it there")
        end

        @run = nil
        run.stopped = true
        return if run.fiber == Fiber.current

        @client.interrupt(run.fiber)
        await(run)
      end

      # Lets a run that settled with an error end by itself.
      private def finish : Nil
        run = @run
        @run = nil
        await(run) if run
      end

      private def await(run : Run) : Nil
        select
        when run.finished.receive?
        when timeout(STOP_TIMEOUT.seconds)
        end
      end
    end
  end
end
