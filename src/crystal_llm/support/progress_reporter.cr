# ported from lib/ruby_llm/support/progress_reporter.rb @ ruby_llm 2.3.0
require "./fiber_local"

module CrystalLLM
  module Support
    # Carries the progress of work that runs inside a chat operation, such as
    # a tool call, to whoever listens for it. The chat installs a listener for
    # the current fiber; `report` hands it a Progress. Each concurrent tool
    # call installs its own listener, so its reports reach only its own
    # callback.
    #
    # Divergence: ruby_llm keeps the listener in fiber storage, which child
    # fibers inherit. Crystal fibers do not inherit it; see `FiberStorage`.
    #
    # :nodoc:
    module ProgressReporter
      LISTENER = FiberLocal(Proc(Progress, Nil)).new

      def self.listen(listener : Proc(Progress, Nil)?, &)
        LISTENER.with(listener) { yield }
      end

      def self.listener : Proc(Progress, Nil)?
        LISTENER.get
      end

      def self.report(progress : Progress) : Nil
        listener.try(&.call(progress))
      end
    end
  end
end
