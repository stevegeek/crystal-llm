# ported from lib/ruby_llm/evaluation/runner.rb @ ruby_llm 2.3.0
require "json"

module CrystalLLM
  class Evaluation
    # Runs one case on a fresh evaluation instance: setup, perform, and
    # assertions in a "perform" workflow step, the evaluators in an
    # "evaluate" step, teardown always, and the usage of each phase.
    #
    # Divergences from ruby_llm:
    # - The runner is an `Instrumenter` subscribed for the trial, and it
    #   tells its usage apart by a `FiberLocal` naming the phase (ruby_llm:
    #   `Fiber[:ruby_llm_evaluation_usage]`). Crystal fibers do not inherit
    #   it, so a fiber the application spawns counts only when it carries
    #   `Support::FiberStorage` across (as CrystalLLM's own fibers do).
    # - Any exception is recorded (ruby_llm rescues StandardError).
    #
    # :nodoc:
    class Runner < Instrumenter
      # The phase of each runner whose trial the current fiber works for.
      USAGE_CONTEXT = Support::FiberLocal(Hash(Runner, String)).new

      @evidence : Evidence? = nil
      @assertion_failure : Exception? = nil
      @error : Exception? = nil
      @closed = false

      def initialize(@instance : Evaluation, @test_case : Case, @repetition : Int32,
                     @groups : Hash(Evaluator, Array(Definition)), *, @run_id : String)
        @evaluations = [] of Evaluation::Result
        @usage = {"task" => [] of Accounting::Usage::Entry, "evaluator" => [] of Accounting::Usage::Entry}
        @mutex = Mutex.new
      end

      def run : Trial
        Support::Instrumentation.subscribe(self)
        started = Time.instant
        @instance.prepare(@test_case)
        with_usage("task") do
          run_steps
        ensure
          teardown
        end
        @mutex.synchronize { @closed = true }
        duration = (Time.instant - started).total_seconds
        evidence = @evidence
        Trial.new(test_case: @test_case, repetition: @repetition, result: @instance.returned,
          output: evidence.try(&.output), evidence: evidence.try(&.data), evaluations: @evaluations,
          assertion_count: @instance.assertion_count, assertion_failure: @assertion_failure,
          error: @error, duration: duration, task_usage: @usage["task"], evaluator_usage: @usage["evaluator"])
      ensure
        @mutex.synchronize { @closed = true }
        Support::Instrumentation.unsubscribe(self)
      end

      def instrument(name : String, payload : Support::Instrumentation::Payload,
                     &block : Support::Instrumentation::Payload -> T) : T forall T
        phase = USAGE_CONTEXT.get.try(&.[self]?)
        if name == "usage.crystal_llm" && phase
          entry = Accounting::Usage::Entry.new(
            operation: payload["operation"].as(String), provider: payload["provider"].as(String),
            model: payload["model"]?.as(String?), status: payload["status"].as(String),
            tokens: payload["tokens"]?.as(Tokens?), cost: payload["cost"]?.as(Cost?))
          @mutex.synchronize { @usage[phase] << entry unless @closed }
        end
        block.call(payload)
      end

      private def run_steps : Nil
        metadata = {case: @test_case.name, repetition: @repetition}
        CrystalLLM.workflow(@instance.class.name, id: @run_id, metadata: metadata) do |workflow|
          workflow.step("perform") { perform }
          with_usage("evaluator") { workflow.step("evaluate") { evaluate } } if @evidence
          nil
        end
      end

      private def perform : Nil
        @instance.setup
        @evidence = @instance.execute
        @instance.assertions
      rescue error
        if Assertions.failure?(error)
          @assertion_failure = error
        else
          @error = error
        end
      end

      private def evaluate : Nil
        evidence = @evidence || return
        data = @test_case.to_h.reject("name")
        data["actual"] = evidence.data
        @groups.each do |backend, criteria|
          @evaluations.concat(backend.call(data, criteria, attachments: evidence.attachments))
        rescue error
          @evaluations.concat(criteria.map { |criterion| Evaluation::Result.new(name: criterion.name, error: error) })
        end
      end

      private def teardown : Nil
        @instance.teardown
      rescue error
        if Assertions.failure?(error)
          @assertion_failure ||= error
        else
          @error ||= error
        end
      end

      private def with_usage(phase : String, &)
        previous = USAGE_CONTEXT.get
        USAGE_CONTEXT.set((previous || {} of Runner => String).merge({self => phase}))
        begin
          yield
        ensure
          USAGE_CONTEXT.set(previous)
        end
      end
    end
  end
end
