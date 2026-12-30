# ported from lib/ruby_llm/probability.rb @ ruby_llm 2.3.0
require "json"

module CrystalLLM
  # The probability that a judgment's yes/no question is true.
  class Probability
    include Support::Inspectable

    # Returns the probability of yes, between 0 and 1.
    getter probability : Float64

    # :nodoc:
    def initialize(*, probability : Number)
      @probability = probability.to_f64
    end

    # Returns "probability".
    def type : String
      "probability"
    end

    # Returns the answer as a Hash.
    def to_h : Hash(String, JSON::Any)
      {"type" => JSON::Any.new(type), "probability" => JSON::Any.new(probability)}
    end

    # :nodoc:
    def inspect_attributes
      {probability: probability}
    end
  end
end
