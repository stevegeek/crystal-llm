# ported from lib/ruby_llm/mcp/listener.rb @ ruby_llm 2.2.3
require "json"
require "./client"
require "./error"

module CrystalLLM
  class MCP
    # Keeps a subscription to a server's changes open in a fiber of its own,
    # so the notifications reach the MCP while chats and requests go on.
    # `start` returns once the server acknowledges the subscription. When a
    # stream ends, the listener subscribes again after a delay that starts at
    # a second and doubles up to a minute, and gives up when the server agrees
    # to send nothing or does not know the method. Changes made in between
    # are lost, so once the server acknowledges again, the *resumed* Proc
    # receives what the listener listens to.
    #
    # Stopping ends the subscription. A callback that is running finishes
    # first, and none runs after. The fiber reports no progress to a chat
    # that started it, attributes no usage to its owner, and belongs to no
    # workflow.
    #
    # Divergence: ruby_llm stops the listener's thread by raising
    # CancelledError in it. A Crystal fiber can't be raised into, so a stop
    # marks the run stopped, which its cancellation checkpoint then raises,
    # and closes the streams the transport keeps open for it
    # (`Client#interrupt`). There is no Rails executor and no fork to follow.
    #
    # :nodoc:
    class Listener
      alias Message = Transport::Message

      RETRY_DELAY     =  1.0
      MAX_RETRY_DELAY = 60.0
      STOP_TIMEOUT    =  5.0

      # One subscription's run in its fiber.
      private class Run
        getter changes : Message
        getter finished = Channel(Nil).new
        property? stopped : Bool = false
        property fiber : Fiber? = nil

        def initialize(@changes : Message)
        end
      end

      @client : Client
      @name : String
      @timeout : Float64
      @resumed : Proc(Message, Nil)?
      @on_notification : Proc(Message, Nil)
      @control : Mutex
      @acknowledged : Channel(Nil)
      @run : Run? = nil
      @state : Message | Exception | Nil = nil

      def initialize(@client : Client, *, @name : String, @timeout : Float64,
                     @resumed : Proc(Message, Nil)? = nil, &on_notification : Message ->)
        @on_notification = on_notification
        @control = Mutex.new
        @acknowledged = Channel(Nil).new(1)
      end

      # Listens for *changes*, a subscriptions/listen filter, instead of
      # whatever the listener heard before. Returns the changes the server
      # agreed to send, or nil when there is nothing to listen for.
      def start(changes : Message) : Message?
        @control.synchronize do
          state = @state
          if running? && changes == @run.try(&.changes) && state.is_a?(Message)
            next state
          end

          halt
          changes.empty? ? nil : launch(changes)
        end
      end

      def stop : Nil
        @control.synchronize { halt }
      end

      private def running? : Bool
        run = @run
        !run.nil? && !run.stopped? && !run.finished.closed?
      end

      private def launch(changes : Message) : Message?
        run = Run.new(changes)
        @run = run
        @state = nil
        clear_acknowledgment
        fiber = spawn(name: "crystal_llm-mcp-listener") do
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
        run.fiber = fiber
        acknowledgment
      end

      private def acknowledgment : Message?
        settled = settle_within(@timeout)
        state = @state
        return state if state.is_a?(Message)

        halt
        raise state if settled && state.is_a?(Exception)

        raise Error.new("#{@name} did not acknowledge the subscription")
      end

      private def settle_within(timeout : Float64) : Bool
        deadline = Time.instant + timeout.seconds
        until @state
          remaining = deadline - Time.instant
          return false unless remaining.positive?

          select
          when @acknowledged.receive
          when timeout(remaining)
          end
        end
        true
      end

      private def run(run : Run) : Nil
        delay = RETRY_DELAY
        loop do
          opened = Time.instant
          ending = subscribe(run)
          break if run.stopped? || !again?(ending)

          delay = RETRY_DELAY if (Time.instant - opened).total_seconds >= MAX_RETRY_DELAY
          pause(delay * (1 + rand) / 2, ending)
          delay = {delay * 2, MAX_RETRY_DELAY}.min
        end
      rescue CancelledError
        nil
      end

      private def pause(seconds : Float64, ending : Exception?) : Nil
        reason = ending ? "stopped sending changes: #{ending.message}" : "ended the subscription"
        CrystalLLM.logger.warn { "#{@name} #{reason}; listening again in #{seconds.round(1)}s" }
        Support::Cancellation.pause(seconds)
      end

      private def subscribe(run : Run) : Exception?
        @client.listen(run.changes) { |notification| receive(run, notification) }
        nil
      rescue error : CancelledError
        raise error
      rescue error : Exception
        error
      end

      private def receive(run : Run, notification : Message) : Nil
        raise CancelledError.new if run.stopped?

        acknowledged = Support::JSONValue.string?(notification["method"]?) == Client::ACKNOWLEDGED
        listened = Support::JSONValue.hash?(Support::JSONValue.dig?(notification, "params", "notifications")) ||
                   {} of String => JSON::Any
        resumed = @resumed
        resume = acknowledged && resumed && @state.is_a?(Message)
        dispatch(@on_notification, notification)
        dispatch(resumed, listened) if resume && resumed
        settle(listened) if acknowledged
      end

      # A callback runs to its end: a stop does not cut it short.
      private def dispatch(callback : Proc(Message, Nil), argument : Message) : Nil
        Support::Cancellation.watch(nil) { callback.call(argument) }
      rescue error : CancelledError
        raise error
      rescue error : Exception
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
        @run = nil
        return unless run && !run.finished.closed?

        run.stopped = true
        @client.interrupt
        return if run.fiber == Fiber.current

        select
        when run.finished.receive?
        when timeout(STOP_TIMEOUT.seconds)
        end
      end
    end
  end
end
