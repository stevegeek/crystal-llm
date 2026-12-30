# ported from lib/ruby_llm/model/price_override.rb @ ruby_llm 2.3.0
require "json"
require "./pricing_tier"

module CrystalLLM
  class Model
    # Checks the prices `Configuration#price` takes, in the shape of a model's
    # registry pricing, and lays them over that pricing.
    #
    # Divergence: prices are read from a NamedTuple or a Hash into the
    # String-keyed `Hash(String, JSON::Any)` that `Pricing` reads.
    #
    # :nodoc:
    module PriceOverride
      extend self

      TOKENS = PricingTier::ATTRIBUTES
      MEDIA  = %w[input_per_million output_per_million]
      INPUT  = %w[input_per_million]
      UNITS  = {"standard" => INPUT, "batch" => INPUT}

      CATEGORIES = {
        "text_tokens"   => {"standard" => TOKENS, "batch" => TOKENS, "long_context" => TOKENS},
        "images"        => {"standard" => MEDIA},
        "audio_tokens"  => {"standard" => MEDIA},
        "embeddings"    => {"standard" => INPUT},
        "characters"    => UNITS,
        "audio_seconds" => UNITS,
        "search_units"  => UNITS,
      }

      THRESHOLD = "long_context_threshold"

      # The keys 2.2.3 took, each as the category and attribute it named.
      FLAT = {
        "input"         => {"text_tokens", "input_per_million"},
        "output"        => {"text_tokens", "output_per_million"},
        "cache_read"    => {"text_tokens", "cache_read_input_per_million"},
        "cache_write"   => {"text_tokens", "cache_write_input_per_million"},
        "characters"    => {"characters", "input_per_million"},
        "audio_seconds" => {"audio_seconds", "input_per_million"},
        "search_units"  => {"search_units", "input_per_million"},
      }

      def parse(prices : NamedTuple | Hash) : Hash(String, JSON::Any)
        data = Support::JSONValue.any(prices).as_h
        flat = data.select { |key, value| FLAT.has_key?(key) && value.as_h?.nil? }
        raise ArgumentError.new(flat_message(flat)) unless flat.empty?

        check(data, CATEGORIES.keys, "price category", "price categories")
        data.each { |category, tiers| check_category(category, tiers) }
        Support::Utils.deep_dup(data)
      end

      def apply(data : Hash(String, JSON::Any), prices : Hash(String, JSON::Any)) : Hash(String, JSON::Any)
        merged = Support::Utils.deep_merge(data, prices)
        text = prices["text_tokens"]?.try(&.as_h?)
        return merged unless text

        merged_text = merged["text_tokens"].as_h
        follow_thinking(data["text_tokens"]?.try(&.as_h?), merged_text, text)
        merged_text.delete("context_tiers") if text.has_key?(THRESHOLD)
        merged
      end

      private def check_category(category : String, tiers : JSON::Any) : Nil
        keys = CATEGORIES[category].keys
        keys += [THRESHOLD] if category == "text_tokens"
        tier_values = check(tiers, keys, "#{category} key", "#{category} keys", category)
        tier_values.each do |tier, values|
          check_tier("#{category} #{tier}", values, CATEGORIES[category][tier]) unless tier == THRESHOLD
        end
        check_threshold(tier_values) if category == "text_tokens"
      end

      private def check_tier(label : String, values : JSON::Any, fields : Array(String)) : Nil
        check(values, fields, "#{label} price", "#{label} prices", label).each do |field, price|
          number = Support::JSONValue.float?(price)
          unless number && number.finite?
            raise ArgumentError.new("The #{label} #{field} must be a number, got #{price.raw.inspect}")
          end
          if number.negative?
            raise ArgumentError.new("The #{label} #{field} must not be negative, got #{price.raw.inspect}")
          end
        end
      end

      private def check(values : JSON::Any, keys : Array(String), name : String, names : String,
                        owner : String) : Hash(String, JSON::Any)
        hash = values.as_h?
        unless hash
          raise ArgumentError.new("The #{owner} prices must be a Hash of #{keys.join(", ")}, got #{values.raw.inspect}")
        end

        check(hash, keys, name, names)
      end

      private def check(values : Hash(String, JSON::Any), keys : Array(String), name : String,
                        names : String) : Hash(String, JSON::Any)
        raise ArgumentError.new("No price given. Valid #{names}: #{keys.join(", ")}") if values.empty?

        unknown = values.keys - keys
        return values if unknown.empty?

        raise ArgumentError.new("Unknown #{name}: #{unknown.join(", ")}. Valid #{names}: #{keys.join(", ")}")
      end

      private def check_threshold(tiers : Hash(String, JSON::Any)) : Nil
        threshold = tiers[THRESHOLD]?.try(&.raw)
        if tiers.has_key?(THRESHOLD) && !(threshold.is_a?(Int64) && threshold.positive?)
          raise ArgumentError.new("The text_tokens long_context_threshold must be a positive Integer of tokens, " \
                                  "got #{threshold.inspect}")
        end
        return unless tiers.has_key?("long_context") && threshold.nil?

        raise ArgumentError.new("Give text_tokens long_context_threshold with long_context: " \
                                "the prompt size in tokens above which its prices apply")
      end

      private def flat_message(flat : Hash(String, JSON::Any)) : String
        nested = flat.group_by { |(key, _)| FLAT[key].first }.map do |category, prices|
          fields = prices.join(", ") { |(key, price)| "#{FLAT[key].last}: #{price.raw.inspect}" }
          "#{category}: {standard: {#{fields}}}"
        end
        given = flat.join(", ") { |(key, price)| "#{key}: #{price.raw.inspect}" }
        "Prices take the shape of Model#pricing: pass #{nested.join(", ")} in place of #{given}"
      end

      # A thinking price that equals the output price is the same price, so it
      # follows a new output price set without one.
      private def follow_thinking(listed : Hash(String, JSON::Any)?, merged : Hash(String, JSON::Any),
                                  prices : Hash(String, JSON::Any)) : Nil
        prices.each do |tier, values|
          given = values.as_h?
          next unless given && given.has_key?("output_per_million")
          next if given.has_key?("reasoning_output_per_million")

          listed_tier = listed.try(&.[tier]?).try(&.as_h?)
          thinking = Support::JSONValue.float?(listed_tier.try(&.["reasoning_output_per_million"]?))
          next if thinking.nil?
          next unless thinking == Support::JSONValue.float?(listed_tier.try(&.["output_per_million"]?))

          merged[tier].as_h["reasoning_output_per_million"] = given["output_per_million"]
        end
      end
    end
  end
end
