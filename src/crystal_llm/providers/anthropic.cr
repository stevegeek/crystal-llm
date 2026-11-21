# ported from lib/ruby_llm/providers/anthropic.rb @ ruby_llm 2.2.3
require "json"
require "./anthropic/capabilities"

# The options `register` defines at runtime in ruby_llm.
class CrystalLLM::Configuration
  nilable_string_option anthropic_api_key
  nilable_string_option anthropic_api_base
  nilable_string_option anthropic_protocol
end

module CrystalLLM
  module Providers
    # Anthropic Claude API integration.
    class Anthropic < Provider
      private SONNET_55_MODEL_IDS           = %w[claude-sonnet-5-5 anthropic.claude-sonnet-5-5]
      private CACHE_WRITE_INPUT_MULTIPLIERS = {"1h" => 2.0}

      protocol :anthropic, Protocols::Anthropic, batches: Protocols::Anthropic::Batches
      protocol :files, Protocols::Anthropic::Files

      def api_base : String
        configured_api_base("anthropic_api_base", "https://api.anthropic.com", endpoints: /\/v1\/messages\z/)
      end

      def headers : Hash(String, String)
        {
          "x-api-key"         => @config.anthropic_api_key,
          "anthropic-version" => "2023-06-01",
        }.compact
      end

      def account_identity : String?
        account_digest(api_base, @config.anthropic_api_key)
      end

      # :nodoc:
      def batch_cost_multiplier(*, model : Model, component : Cost::Component) : Float64?
        0.5
      end

      # :nodoc:
      def self.models_dev_provider_ids : Array(String)
        %w[anthropic]
      end

      def self.capabilities : CapabilityAugmenter?
        Anthropic::Capabilities
      end

      # Whether turning thinking off on *model_id* leaves it thinking
      # between tool calls. `Protocols::Anthropic` asks this of whichever
      # provider serves it.
      #
      # :nodoc:
      def self.between_tools_off?(model_id : String) : Bool
        SONNET_55_MODEL_IDS.includes?(model_id)
      end

      # :nodoc:
      def self.thinking_off_control(model_id : String) : Hash(String, JSON::Any)?
        {"enabled" => JSON::Any.new(false)} if between_tools_off?(model_id)
      end

      # models.dev prices the five-minute cache write; Anthropic bills a
      # one-hour write at twice the input price.
      #
      # :nodoc:
      def self.cache_write_input_multiplier(model_id : String, ttl : String) : Float64?
        CACHE_WRITE_INPUT_MULTIPLIERS[ttl]?
      end

      def self.configuration_options : Array(String)
        %w[anthropic_api_key anthropic_api_base]
      end

      def self.configuration_requirements : Array(String)
        %w[anthropic_api_key]
      end
    end
  end

  Provider.register :anthropic, Providers::Anthropic
end
