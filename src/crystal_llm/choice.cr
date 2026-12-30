# ported from lib/ruby_llm/choice.rb @ ruby_llm 2.3.0
require "json"

module CrystalLLM
  # A selected judgment option and its full probability distribution.
  #
  # Divergence from ruby_llm: options are Strings (ruby_llm keeps a declared
  # Symbol a Symbol), so `choice` and the keys of `probabilities` are Strings.
  class Choice
    include Support::Inspectable

    # Returns the selected option.
    getter choice : String

    # Returns each declared option's probability.
    getter probabilities : Hash(String, Float64)

    # Returns the provider's confidence in the distribution, between 0 and 1.
    getter confidence : Float64

    # :nodoc:
    def initialize(*, choice : String | Symbol, probabilities : Hash, confidence : Number)
      @choice = choice.to_s
      @probabilities = probabilities.to_h { |option, probability| {option.to_s, probability.to_f64} }
      @confidence = confidence.to_f64
    end

    # Returns "choice".
    def type : String
      "choice"
    end

    # Returns the answer as a Hash.
    def to_h : Hash(String, JSON::Any)
      {
        "type"          => JSON::Any.new(type),
        "choice"        => JSON::Any.new(choice),
        "probabilities" => JSON::Any.new(probabilities.transform_values { |value| JSON::Any.new(value) }),
        "confidence"    => JSON::Any.new(confidence),
      }
    end

    # :nodoc:
    def inspect_attributes
      {choice: choice, confidence: confidence}
    end
  end
end
