# ported from lib/ruby_llm/evaluation/result.rb @ ruby_llm 2.3.0
require "json"

module CrystalLLM
  class Evaluation
    # One criterion's verdict or native decision, with its acceptance policy.
    #
    # Divergences from ruby_llm: the name and the status are Strings
    # ("passed", "failed", "measured", "unassessed", "error"), and the value
    # is the union `Value`.
    class Result
      include Support::Inspectable

      # What a criterion's value can be: a verdict (true, false, or nil when
      # the evaluator abstained) or a native decision.
      alias Value = Bool | Probability | Score | Choice | Refusal | Nil

      # Returns the criterion name.
      getter name : String

      # Returns a boolean, Probability, Score, Choice, or Refusal without
      # discarding its distribution.
      getter value : Value

      # Returns the evaluator's explanation, when available.
      getter reason : String?

      # Returns the exception when this criterion could not be evaluated.
      getter error : Exception?

      # Returns the actual evaluator model identifier, when available.
      getter model : String?

      # Returns the evaluator conversation or native judgment, as portable
      # evidence.
      getter evidence : JSON::Any?

      @minimum : Float64?

      # :nodoc:
      def initialize(*, name : String | Symbol, value : Value = nil, @reason : String? = nil, minimum : Number? = nil,
                     @error : Exception? = nil, @model : String? = nil, @evidence : JSON::Any? = nil)
        if !minimum.nil? && !value.is_a?(Probability) && !value.is_a?(Score) && !value.is_a?(Refusal)
          raise ArgumentError.new("Minimum applies only to a probability or score")
        end

        @name = name.to_s
        @value = value
        @minimum = minimum.try(&.to_f64)
      end

      # Returns true when this criterion passed its acceptance policy.
      def passed? : Bool
        status == "passed"
      end

      # :nodoc:
      def decision : Bool?
        return if error

        value = self.value
        return value if value.is_a?(Bool)

        minimum = @minimum
        return if minimum.nil?

        number = case value
                 when Probability then value.probability
                 when Score       then value.score
                 end
        number >= minimum unless number.nil?
      end

      # Returns "passed", "failed", "measured", "unassessed", or "error".
      def status : String
        return "error" if error
        return "unassessed" if value.nil? || value.is_a?(Refusal)

        decision = self.decision
        return "measured" if decision.nil?

        decision ? "passed" : "failed"
      end

      # Returns the measurement, policy, and outcome as a Hash.
      def to_h : Hash(String, JSON::Any)
        value = self.value
        error = self.error
        {
          "name"     => JSON::Any.new(name),
          "status"   => JSON::Any.new(status),
          "value"    => value.is_a?(Bool | Nil) ? JSON::Any.new(value) : JSON::Any.new(value.to_h),
          "reason"   => JSON::Any.new(reason),
          "minimum"  => JSON::Any.new(@minimum),
          "model"    => JSON::Any.new(model),
          "evidence" => evidence || JSON::Any.new(nil),
          "error"    => error ? Evaluation.error_data(error) : JSON::Any.new(nil),
        }
      end

      # :nodoc:
      def inspect_attributes
        {name: name, status: status}
      end
    end
  end
end
