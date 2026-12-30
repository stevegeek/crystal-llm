# ported from lib/ruby_llm/model/pricing.rb @ ruby_llm 2.3.0
require "json"
require "./pricing_category"

module CrystalLLM
  class Model
    # A Pricing groups a model's prices by usage category: text tokens,
    # images, audio tokens, embeddings, and the categories billed in other
    # units (characters, audio seconds, search units). Each category is a
    # PricingCategory. Prices are in USD per million. Instances come from
    # `Model#pricing`.
    #
    #     model = CrystalLLM.models.find "claude-sonnet-5"
    #     model.pricing.text_tokens.input  # => 3.0
    #     model.pricing.text_tokens.output # => 15.0
    class Pricing
      # The pricing categories a model may define.
      CATEGORIES = %w[text_tokens images audio_tokens embeddings characters audio_seconds search_units]

      # :nodoc:
      def initialize(data : Hash(String, JSON::Any) = {} of String => JSON::Any)
        @data = {} of String => PricingCategory

        CATEGORIES.each do |category|
          category_data = data[category]?.try(&.as_h?)
          next if category_data.nil? || empty_pricing?(category_data)

          @data[category] = PricingCategory.new(category_data)
        end
      end

      # Returns the PricingCategory for text token prices, or an empty
      # category if the model has none.
      def text_tokens : PricingCategory
        category("text_tokens")
      end

      # Returns the PricingCategory for image generation prices, or an empty
      # category if the model has none.
      def images : PricingCategory
        category("images")
      end

      # Returns the PricingCategory for audio token prices, or an empty
      # category if the model has none.
      def audio_tokens : PricingCategory
        category("audio_tokens")
      end

      # Returns the PricingCategory for embedding prices, or an empty category
      # if the model has none.
      def embeddings : PricingCategory
        category("embeddings")
      end

      # Returns the PricingCategory for prices per million characters, or an
      # empty category if the model has none.
      def characters : PricingCategory
        category("characters")
      end

      # Returns the PricingCategory for prices per million seconds of audio,
      # or an empty category if the model has none.
      def audio_seconds : PricingCategory
        category("audio_seconds")
      end

      # Returns the PricingCategory for prices per million search units, or an
      # empty category if the model has none.
      def search_units : PricingCategory
        category("search_units")
      end

      # Returns the category named *name*, or nil when *name* is not one of
      # `CATEGORIES`. The Crystal analog of ruby_llm's
      # `pricing.public_send(category) if pricing.respond_to?(category)`.
      #
      # :nodoc:
      def category?(name : String) : PricingCategory?
        category(name) if CATEGORIES.includes?(name)
      end

      # Returns the pricing data as a nested Hash keyed by category.
      # Categories without prices are omitted.
      def to_h : Hash(String, JSON::Any)
        @data.transform_values { |category| JSON::Any.new(category.to_h) }
      end

      private def category(name : String) : PricingCategory
        @data[name]? || PricingCategory.new
      end

      private def empty_pricing?(data : Hash(String, JSON::Any)) : Bool
        PricingCategory::TIERS.each do |tier|
          tier_data = data[tier]?.try(&.as_h?)
          next unless tier_data

          tier_data.each_value do |value|
            return false unless value.raw.nil?
          end
        end

        true
      end
    end
  end
end
