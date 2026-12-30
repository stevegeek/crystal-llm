# ported from lib/ruby_llm/support/cancellation.rb @ ruby_llm 2.3.0
require "./fiber_local"

module CrystalLLM
  module Support
    # Lets work that runs inside a chat operation, such as a tool waiting on a
    # remote server, stop when the chat is cancelled. The chat installs a
    # checkpoint for the current fiber; `check` raises CancelledError once the
    # chat has been cancelled.
    #
    # Divergences:
    # - ruby_llm keeps the checkpoint in fiber storage, which child fibers
    #   inherit. Crystal fibers do not inherit it; see `FiberStorage`.
    # - Nothing in Crystal raises into another fiber, so `uninterrupted` has
    #   nothing to defer and only runs its block. A cancelled or expired call
    #   stops at its next `check`.
    #
    # :nodoc:
    module Cancellation
      CHECK_INTERVAL = 0.1

      # Stops a tool call past its timeout. A CancelledError, so the work it
      # interrupts cleans up as for a cancelled chat, such as an MCP request
      # telling its server.
      class Expired < CancelledError; end

      CHECKPOINT = FiberLocal(Proc(Nil)).new

      def self.watch(checkpoint : Proc(Nil)?, &)
        CHECKPOINT.with(checkpoint) { yield }
      end

      # Watches *checkpoint* along with the one around it until the block
      # returns, after which a fiber that outlives it stops for neither.
      def self.nest(checkpoint : Proc(Nil), &)
        around = CHECKPOINT.get
        active = true
        nested = -> do
          if active
            around.try(&.call)
            checkpoint.call
          end
          nil
        end
        begin
          watch(nested) { yield }
        ensure
          active = false
        end
      end

      # Runs the block to its end. See the divergences above.
      def self.uninterrupted(&)
        yield
      end

      def self.check : Nil
        CHECKPOINT.get.try(&.call)
      end

      def self.pause(seconds : Number) : Nil
        deadline = Time.instant + seconds.seconds
        loop do
          check
          remaining = deadline - Time.instant
          break unless remaining.positive?

          sleep({remaining, CHECK_INTERVAL.seconds}.min)
        end
      end
    end
  end
end
