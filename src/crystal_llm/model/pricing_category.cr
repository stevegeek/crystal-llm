# ported from lib/ruby_llm/model/pricing_category.rb @ ruby_llm 2.3.0
require "json"
require "./pricing_tier"

module CrystalLLM
  class Model
    # A PricingCategory holds the standard, batch, and long-context pricing
    # tiers for one kind of model usage, such as text tokens or images.
    # `Model#pricing` returns a Pricing collection whose categories are
    # PricingCategory instances. Prices are in USD per million tokens.
    #
    #     model = CrystalLLM.models.find "claude-sonnet-5"
    #     category = model.pricing.text_tokens
    #     category.input  # => 3.0
    #     category.output # => 15.0
    class PricingCategory
      # The billing tiers a category may define.
      TIERS = %w[standard batch long_context]

      # The standard-tier PricingTier, or nil when the model has no standard
      # pricing for this category.
      getter standard : PricingTier?

      # The batch-tier PricingTier, or nil when the model has no batch pricing
      # for this category.
      getter batch : PricingTier?

      # The long-context PricingTier, or nil when the model has no separate
      # rates for prompts above `long_context_threshold`.
      getter long_context : PricingTier?

      # Prompt-size threshold (in tokens) above which long-context rates
      # apply, or nil when the model has no long-context tier.
      getter long_context_threshold : Int64?

      @context_tiers : Array({Int64, PricingTier?})

      # :nodoc:
      def initialize(data : Hash(String, JSON::Any) = {} of String => JSON::Any)
        @standard = tier_from(data["standard"]?)
        @batch = tier_from(data["batch"]?)
        @long_context = tier_from(data["long_context"]?)
        @long_context_threshold = Support::JSONValue.integer?(data["long_context_threshold"]?)
        @context_tiers = context_tiers_from(data["context_tiers"]?)
      end

      # Returns the standard-tier input price in USD per million tokens, or
      # nil if the price is missing.
      def input : Float64?
        standard.try(&.input_per_million)
      end

      # Returns the standard-tier output price in USD per million tokens, or
      # nil if the price is missing.
      def output : Float64?
        standard.try(&.output_per_million)
      end

      # Returns the standard-tier cache read price in USD per million tokens,
      # or nil if the price is missing.
      def cache_read_input : Float64?
        standard.try(&.cache_read_input_per_million)
      end

      # Returns the standard-tier cache write price in USD per million tokens,
      # or nil if the price is missing.
      def cache_write_input : Float64?
        standard.try(&.cache_write_input_per_million)
      end

      # Returns the standard-tier reasoning output price in USD per million
      # tokens, or nil if the price is missing.
      def reasoning_output : Float64?
        standard.try(&.reasoning_output_per_million)
      end

      # Returns the PricingTier that applies for a prompt of the given size:
      # the tier of the largest context size the prompt exceeds, otherwise
      # `standard`.
      def tier_for(prompt_tokens : Int) : PricingTier?
        @context_tiers.find { |(size, _)| prompt_tokens > size }.try(&.last) || standard
      end

      # Returns a Hash with present tier hashes and optional
      # "long_context_threshold", omitting absent entries.
      def to_h : Hash(String, JSON::Any)
        result = {} of String => JSON::Any
        standard.try { |tier| result["standard"] = JSON::Any.new(tier.to_h) }
        batch.try { |tier| result["batch"] = JSON::Any.new(tier.to_h) }
        long_context.try { |tier| result["long_context"] = JSON::Any.new(tier.to_h) }
        long_context_threshold.try { |threshold| result["long_context_threshold"] = JSON::Any.new(threshold) }
        result
      end

      # Builds long-context rates and threshold from a models.dev-style cost
      # Hash (as stored on `Model#metadata` under "cost"). Returns
      # `{rates, threshold}`, or `{nil, nil}` when the cost has no context
      # tier.
      #
      # :nodoc:
      def self.long_context_from_cost(cost : Hash(String, JSON::Any)?) : {Hash(String, JSON::Any)?, Int64?}
        return {nil, nil} if cost.nil? || cost.empty?

        found = context_cost(cost)
        return {nil, nil} unless found

        entry, threshold = found
        rates = context_rates(entry)
        rates.empty? ? {nil, nil} : {rates, threshold}
      end

      # Every context tier of a models.dev-style cost Hash, as
      # `{size, rates}` pairs.
      #
      # :nodoc:
      def self.context_tiers_from_cost(cost : Hash(String, JSON::Any)?) : Array({Int64, Hash(String, JSON::Any)})
        return [] of {Int64, Hash(String, JSON::Any)} if cost.nil?

        # An explicitly typed Array and `<<`: a `compact_map` of these
        # tuples does not compile once a program subclasses a Hash (see
        # PORTING.md, "Compiler pitfalls").
        tiers = [] of {Int64, Hash(String, JSON::Any)}
        context_entries(cost).each do |entry|
          size = Support::JSONValue.integer?(entry["tier"]?.try(&.as_h?).try(&.["size"]?))
          rates = context_rates(entry)
          tiers << {size, rates} if size && !rates.empty?
        end
        tiers
      end

      private def self.context_rates(entry : Hash(String, JSON::Any)) : Hash(String, JSON::Any)
        rates = {} of String => JSON::Any
        {
          "input_per_million"             => "input",
          "output_per_million"            => "output",
          "cache_read_input_per_million"  => "cache_read",
          "cache_write_input_per_million" => "cache_write",
          "reasoning_output_per_million"  => "reasoning",
        }.each do |attribute, key|
          value = Support::JSONValue.presence(entry[key]?)
          rates[attribute] = value if value
        end
        rates
      end

      private def self.context_entries(cost : Hash(String, JSON::Any)) : Array(Hash(String, JSON::Any))
        tiers = cost["tiers"]?.try(&.as_a?) || [] of JSON::Any
        tiers.compact_map do |entry|
          hash = entry.as_h?
          next unless hash

          type = Support::JSONValue.string?(hash["tier"]?.try(&.as_h?).try(&.["type"]?))
          hash if type == "context"
        end
      end

      private def self.context_cost(cost : Hash(String, JSON::Any)) : {Hash(String, JSON::Any), Int64?}?
        if context_tier = context_entries(cost).first?
          {context_tier, Support::JSONValue.integer?(context_tier["tier"]?.try(&.as_h?).try(&.["size"]?))}
        elsif over_200k = cost["context_over_200k"]?.try(&.as_h?)
          {over_200k, 200_000_i64}
        end
      end

      # *tiers* is an array of `[size, rates]` pairs, as `Model` builds it
      # from the cost metadata. Largest size first.
      private def context_tiers_from(tiers : JSON::Any?) : Array({Int64, PricingTier?})
        by_size = {} of Int64 => PricingTier?
        (tiers.try(&.as_a?) || [] of JSON::Any).each do |pair|
          parts = pair.as_a?
          next unless parts && parts.size == 2

          size = Support::JSONValue.integer?(parts[0])
          by_size[size] = tier_from(parts[1]) if size
        end
        if (tier = long_context) && (threshold = long_context_threshold)
          by_size[threshold] = tier
        end
        by_size.to_a.sort_by! { |(size, _)| -size }
      end

      private def tier_from(tier_data : JSON::Any?) : PricingTier?
        hash = tier_data.try(&.as_h?)
        return nil if hash.nil? || hash.values.all?(&.raw.nil?)

        PricingTier.new(hash)
      end
    end
  end
end
