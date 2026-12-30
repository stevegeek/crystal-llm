# ported from lib/ruby_llm/providers/mistral.rb @ ruby_llm 2.3.0
require "json"
require "./mistral/capabilities"
require "./mistral/chat_completions"
require "./mistral/conversations"
require "./mistral/input_tokens"
require "../protocols/mistral/files"
require "../protocols/mistral/libraries"
require "../protocols/mistral/voices"

# The options `register` defines at runtime in ruby_llm.
class CrystalLLM::Configuration
  nilable_string_option mistral_api_key
  nilable_string_option mistral_api_base
  nilable_string_option mistral_protocol
end

module CrystalLLM
  module Providers
    # Mistral API integration.
    class Mistral < Provider
      protocol :chat_completions, Mistral::ChatCompletions, batches: Mistral::ChatCompletions::Batches
      protocol :conversations, Mistral::Conversations
      protocol :files, Protocols::Mistral::Files
      protocol :vector_stores, Protocols::Mistral::Libraries
      protocol :voices, Protocols::Mistral::Voices

      def protocol_for(model : Model?, request : Request) : Protocol.class
        return fetch_protocol("conversations") if request.operation == "paint"

        super
      end

      # :nodoc:
      def transcription_done_event_required? : Bool
        true
      end

      # :nodoc:
      def count_tokens(messages : Array(Message), *, model : Model, tools : Hash(String, Tool) = {} of String => Tool,
                       tool_prefs : Protocol::Payload? = nil, thinking : Thinking::Config? = nil,
                       schema : Protocol::Payload? = nil, citations : Bool = false, caching : Protocol::Caching = nil,
                       protocol : String | Symbol | Nil = nil) : Int64
        InputTokens.new(self, model).count_tokens(messages, tools: tools, tool_prefs: tool_prefs, thinking: thinking,
          schema: schema, citations: citations, caching: caching)
      end

      def api_base : String
        configured_api_base("mistral_api_base", "https://api.mistral.ai/v1",
          endpoints: Protocols::ChatCompletions::ENDPOINT_PATHS)
      end

      def headers : Hash(String, String)
        {"Authorization" => "Bearer #{@config.mistral_api_key}"}
      end

      # :nodoc:
      def batch_cost_multiplier(*, model : Model, component : Cost::Component) : Float64?
        0.5
      end

      # :nodoc:
      def self.open_telemetry_name : String
        "mistral_ai"
      end

      # :nodoc:
      def self.models_dev_provider_ids : Array(String)
        %w[mistral]
      end

      def self.capabilities : CapabilityAugmenter?
        Mistral::Capabilities
      end

      # :nodoc:
      def self.models_dev_alias(model_id : String, models_dev_by_key : Hash(String, Model),
                                provider_model : Model? = nil) : Model?
        Mistral::Models.models_dev_alias(model_id, models_dev_by_key, provider_model)
      end

      def self.configuration_options : Array(String)
        %w[mistral_api_key mistral_api_base]
      end

      def self.configuration_requirements : Array(String)
        %w[mistral_api_key]
      end
    end
  end

  Provider.register :mistral, Providers::Mistral
end
