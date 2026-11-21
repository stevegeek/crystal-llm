# ported from lib/ruby_llm/support/cancellation.rb @ ruby_llm 2.2.3
require "./fiber_local"

module CrystalLLM
  module Support
    # Lets work that runs inside a chat operation, such as a tool waiting on a
    # remote server, stop when the chat is cancelled. The chat installs a
    # checkpoint for the current fiber; `check` raises CancelledError once the
    # chat has been cancelled.
    #
    # Divergence: ruby_llm keeps the checkpoint in fiber storage, which child
    # fibers inherit. Crystal fibers do not inherit it; see `FiberStorage`.
    #
    # :nodoc:
    module Cancellation
      CHECK_INTERVAL = 0.1

      CHECKPOINT = FiberLocal(Proc(Nil)).new

      def self.watch(checkpoint : Proc(Nil)?, &)
        CHECKPOINT.with(checkpoint) { yield }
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
