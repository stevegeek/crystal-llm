# ported from lib/ruby_llm/refusal.rb @ ruby_llm 2.3.0
require "json"

module CrystalLLM
  # A provider's refusal to answer one of a judgment's questions.
  class Refusal
    include Support::Inspectable

    # :nodoc:
    def initialize
    end

    # Returns "refusal".
    def type : String
      "refusal"
    end

    # Returns the answer as a Hash.
    def to_h : Hash(String, JSON::Any)
      {"type" => JSON::Any.new(type)}
    end

    # :nodoc:
    def inspect_attributes
      {} of String => String
    end
  end
end
