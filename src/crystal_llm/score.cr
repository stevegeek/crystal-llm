# ported from lib/ruby_llm/score.rb @ ruby_llm 2.2.3
require "json"

module CrystalLLM
  # A probability-weighted position on a judgment's ordered levels.
  #
  # Divergence from ruby_llm: the levels are JSON values (a level that is
  # text is a JSON string; a structured Hash or Array is a JSON object or
  # array), and a level index is an `Int32`.
  class Score
    include Support::Inspectable

    # Returns the weighted score, which can fall between level indexes.
    getter score : Float64

    # Returns the ordered descriptions, preserving structured Hashes and
    # Arrays.
    getter levels : Array(JSON::Any)

    # Returns each zero-based Integer level index's probability.
    getter probabilities : Hash(Int32, Float64)

    # Returns the provider's confidence in the distribution, between 0 and 1.
    getter confidence : Float64

    # TODO(2.0 port): needs Judge::Data (judge/data.rb) — ruby_llm copies
    # *levels* with `Judge::Data.copy`, which deep-freezes the data and
    # rejects what JSON cannot carry. The conversion to JSON values does the
    # second; the non-finite number check is done here until `Judge::Data`
    # is ported.
    #
    # :nodoc:
    def initialize(*, score : Number, levels : Enumerable, probabilities : Hash, confidence : Number)
      @score = score.to_f64
      @levels = levels.map { |level| Score.level(Support::JSONValue.any(level).clone) }.to_a
      @probabilities = probabilities.to_h { |index, probability| {index.to_i32, probability.to_f64} }
      @confidence = confidence.to_f64
    end

    # :nodoc:
    def self.level(value : JSON::Any) : JSON::Any
      case raw = value.raw
      when Float64
        raise ArgumentError.new("Judgment data must contain finite numbers") unless raw.finite?
      when Array
        raw.each { |item| level(item) }
      when Hash
        raw.each_value { |item| level(item) }
      end
      value
    end

    # Returns "score".
    def type : String
      "score"
    end

    # Returns the answer as a Hash.
    def to_h : Hash(String, JSON::Any)
      probabilities = self.probabilities.to_h { |index, value| {index.to_s, JSON::Any.new(value)} }
      {
        "type"          => JSON::Any.new(type),
        "score"         => JSON::Any.new(score),
        "levels"        => JSON::Any.new(levels),
        "probabilities" => JSON::Any.new(probabilities),
        "confidence"    => JSON::Any.new(confidence),
      }
    end

    # :nodoc:
    def inspect_attributes
      {score: score, confidence: confidence}
    end
  end
end
