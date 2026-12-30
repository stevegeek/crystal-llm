# ported from lib/ruby_llm/providers/gemini.rb @ ruby_llm 2.3.0
require "json"
require "../protocols/gemini"
require "../protocols/interactions"
require "../protocols/gemini/decisions"
require "../protocols/gemini/live_transcription"
require "../protocols/gemini/files"
require "../protocols/gemini/file_search_stores"
require "../protocols/gemini/voices"
require "./gemini/capabilities"

# The options `register` defines at runtime upstream are declared here.
class CrystalLLM::Configuration
  nilable_string_option gemini_api_key
  nilable_string_option gemini_api_base
  nilable_string_option gemini_protocol
end

module CrystalLLM
  module Providers
    # Native Gemini API implementation.
    class Gemini < Provider
      include Protocols::Gemini::RetryInfo

      protocol :gemini, Protocols::Gemini, batches: Protocols::Gemini::Batches
      protocol :interactions, Protocols::Interactions
      protocol :decisions, Protocols::Gemini::Decisions
      protocol :live_transcription, Protocols::Gemini::LiveTranscription
      protocol :files, Protocols::Gemini::Files
      protocol :vector_stores, Protocols::Gemini::FileSearchStores
      protocol :research, Protocols::Interactions::Research
      protocol :voices, Protocols::Gemini::Voices

      def protocol_for(model : Model?, request : Request) : Protocol.class
        operation = request.operation
        return fetch_protocol("decisions") if operation == "judge"
        return fetch_protocol("interactions") if operation == "animate"
        if operation == "transcribe" && model
          return fetch_protocol("interactions") if model.id == "gemini-3.5-transcribe"
          return fetch_protocol("live_transcription") if model.id == "gemini-3.5-transcribe-live"
        end

        super
      end

      def api_base : String
        configured_api_base("gemini_api_base", "https://generativelanguage.googleapis.com/v1beta",
          endpoints: /\/models\/[^\/]+:\w+\z/)
      end

      def headers : Hash(String, String)
        {"x-goog-api-key" => @config.gemini_api_key}.compact
      end

      def account_identity : String?
        account_digest(api_base, @config.gemini_api_key)
      end

      def batch_cost_multiplier(*, model : Model, component : Cost::Component) : Float64?
        component.cache_read? || component.cache_write? ? 1.0 : 0.5
      end

      # :nodoc:
      def self.open_telemetry_name : String
        "gcp.gemini"
      end

      # :nodoc:
      def self.models_dev_provider_ids : Array(String)
        %w[google]
      end

      def self.capabilities : CapabilityAugmenter?
        Gemini::Capabilities
      end

      def self.configuration_options : Array(String)
        %w[gemini_api_key gemini_api_base]
      end

      def self.configuration_requirements : Array(String)
        %w[gemini_api_key]
      end
    end
  end

  Provider.register :gemini, Providers::Gemini
end
