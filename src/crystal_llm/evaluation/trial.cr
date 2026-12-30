# ported from lib/ruby_llm/evaluation/trial.rb @ ruby_llm 2.3.0
require "json"

module CrystalLLM
  class Evaluation
    # The recorded outcome of one case and repetition, including failed
    # attempts.
    #
    # Divergences from ruby_llm: the status is a String ("passed",
    # "failed", "measured", "unassessed", "error"), and `result` and
    # `output` are `Returned` values (see there), nil when perform did not
    # complete.
    class Trial
      include Support::Inspectable
      include Accounting::Usage::Result

      # The order in which a status decides a trial's.
      STATUS_ORDER = %w[error failed unassessed measured]

      # Returns the case whose inputs were executed.
      getter test_case : Case

      # Returns the one-based repetition number.
      getter repetition : Int32

      # Returns the original value returned by perform, when it completed.
      getter result : Returned?

      # Returns the primary output extracted from the returned value.
      getter output : Returned?

      # Returns the evidence supplied to evaluators.
      getter evidence : JSON::Any?

      # Returns each criterion's `Evaluation::Result`.
      getter evaluations : Array(Evaluation::Result)

      # Returns the number of assertions attempted.
      getter assertion_count : Int32

      # Returns an assertion failure, or nil.
      getter assertion_failure : Exception?

      # Returns an execution or evidence-conversion error, or nil.
      getter error : Exception?

      # Returns elapsed wall-clock seconds, including evaluators.
      getter duration : Float64?

      @task_usage : Array(Accounting::Usage::Entry)
      @evaluator_usage : Array(Accounting::Usage::Entry)

      # :nodoc:
      def initialize(*, @test_case : Case, @repetition : Int32,
                     task_usage : Array(Accounting::Usage::Entry) = [] of Accounting::Usage::Entry,
                     evaluator_usage : Array(Accounting::Usage::Entry) = [] of Accounting::Usage::Entry,
                     @result : Returned? = nil, @output : Returned? = nil, @evidence : JSON::Any? = nil,
                     evaluations : Array(Evaluation::Result)? = nil, assertion_count : Int = 0,
                     @assertion_failure : Exception? = nil, @error : Exception? = nil, duration : Number? = nil)
        @task_usage = task_usage.dup
        @evaluator_usage = evaluator_usage.dup
        @evaluations = evaluations.try(&.dup) || [] of Evaluation::Result
        @assertion_count = assertion_count.to_i32
        @duration = duration.try(&.to_f64)
        self.crystal_llm_usage_entries = task_usage + evaluator_usage
      end

      # Returns a Tokens aggregate for every provider attempt made during
      # this trial.
      def tokens : Tokens
        crystal_llm_usage_tokens
      end

      # Returns a Cost aggregate for this trial, including task and evaluator
      # requests.
      def cost : Cost
        crystal_llm_usage_cost
      end

      # Returns the task's tokens, including setup, assertions, and teardown
      # requests.
      def task_tokens : Tokens
        Tokens.aggregate(@task_usage.map(&.tokens.as(Tokens?)))
      end

      # Returns the tokens used by the evaluators and their tools.
      def evaluator_tokens : Tokens
        Tokens.aggregate(@evaluator_usage.map(&.tokens.as(Tokens?)))
      end

      # Returns the task's cost, including setup, assertions, and teardown
      # requests.
      def task_cost : Cost
        Cost.aggregate(@task_usage.map(&.cost.as(Cost?)), complete: @task_usage.all?(&.cost_available?))
      end

      # Returns the cost of the evaluators and their tools.
      def evaluator_cost : Cost
        Cost.aggregate(@evaluator_usage.map(&.cost.as(Cost?)), complete: @evaluator_usage.all?(&.cost_available?))
      end

      # Returns "passed", "failed", "measured", "unassessed", or "error".
      # Empty trials are never passes.
      def status : String
        statuses = evaluations.map(&.status)
        statuses << "error" if error
        statuses << "failed" if assertion_failure
        statuses << "measured" if evaluations.empty? && assertion_count.zero?
        STATUS_ORDER.find { |status| statuses.includes?(status) } || "passed"
      end

      # Returns whether every assessment passed and no error occurred.
      def passed? : Bool
        status == "passed"
      end

      # Returns the portable trial record, excluding the live application
      # object.
      def to_h : Hash(String, JSON::Any)
        error = self.error
        {
          "case"              => JSON::Any.new(test_case.to_h),
          "repetition"        => JSON::Any.new(repetition.to_i64),
          "status"            => JSON::Any.new(status),
          "evidence"          => evidence || JSON::Any.new(nil),
          "evaluations"       => JSON::Any.new(evaluations.map { |item| JSON::Any.new(item.to_h) }),
          "assertion_count"   => JSON::Any.new(assertion_count.to_i64),
          "assertion_failure" => JSON::Any.new(assertion_failure.try(&.message)),
          "duration"          => JSON::Any.new(duration),
          "error"             => error ? Evaluation.error_data(error) : JSON::Any.new(nil),
          "tokens"            => JSON::Any.new(tokens.to_h),
          "cost"              => JSON::Any.new(cost.to_h),
          "task_tokens"       => JSON::Any.new(task_tokens.to_h),
          "evaluator_tokens"  => JSON::Any.new(evaluator_tokens.to_h),
          "task_cost"         => JSON::Any.new(task_cost.to_h),
          "evaluator_cost"    => JSON::Any.new(evaluator_cost.to_h),
        }
      end

      # :nodoc:
      def inspect_attributes
        {case: test_case.name, repetition: repetition, status: status}
      end
    end
  end
end
