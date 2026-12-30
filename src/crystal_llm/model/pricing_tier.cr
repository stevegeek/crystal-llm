# ported from lib/ruby_llm/model/pricing_tier.rb @ ruby_llm 2.3.0
require "json"

module CrystalLLM
  class Model
    # A PricingTier holds the prices a model charges within one billing tier,
    # such as standard, batch, or long_context. Each price is in USD per one
    # million tokens, or per million units of a category billed in other
    # units, such as `Pricing#characters`. Prices missing from the registry
    # read as nil. A zero price means the usage is free.
    #
    # Instances come from `PricingCategory#standard`, `#batch`, and
    # `#long_context`:
    #
    #     model = CrystalLLM.models.find "claude-sonnet-5"
    #     tier = model.pricing.text_tokens.standard
    #     tier.try(&.input_per_million)  # => 3.0
    #     tier.try(&.output_per_million) # => 15.0
    #
    # Divergence: readers return `Float64`; `to_h` keeps each number as the
    # registry wrote it.
    class PricingTier
      # The names of the price readers a tier responds to.
      ATTRIBUTES = %w[
        input_per_million
        output_per_million
        cache_read_input_per_million
        cache_write_input_per_million
        reasoning_output_per_million
      ]

      # :nodoc:
      def initialize(data : Hash(String, JSON::Any) = {} of String => JSON::Any)
        @values = {} of String => JSON::Any

        data.each do |key, value|
          next if value.raw.nil?

          @values[key] = value
        end
      end

      # Returns the USD price per million input tokens, or nil if the price is
      # missing.
      def input_per_million : Float64?
        price("input_per_million")
      end

      # Returns the USD price per million output tokens, or nil if the price
      # is missing.
      def output_per_million : Float64?
        price("output_per_million")
      end

      # Returns the USD price per million input tokens read from the
      # provider's prompt cache, or nil if the price is missing.
      def cache_read_input_per_million : Float64?
        price("cache_read_input_per_million")
      end

      # Returns the USD price per million input tokens written to the
      # provider's prompt cache, or nil if the price is missing.
      def cache_write_input_per_million : Float64?
        price("cache_write_input_per_million")
      end

      # Returns the USD price per million reasoning output tokens, or nil if
      # the price is missing.
      def reasoning_output_per_million : Float64?
        price("reasoning_output_per_million")
      end

      # Returns the price named *attribute* (one of `ATTRIBUTES`), or nil.
      # The Crystal analog of ruby_llm's `tier.public_send(attribute)`.
      #
      # :nodoc:
      def price(attribute : String) : Float64?
        Support::JSONValue.float?(@values[attribute]?)
      end

      # Returns a new Hash of the tier's prices. Missing prices are omitted.
      #
      #     tier.to_h
      #     # => {"input_per_million" => 3, "output_per_million" => 15, ...}
      def to_h : Hash(String, JSON::Any)
        @values.dup
      end
    end
  end
end
