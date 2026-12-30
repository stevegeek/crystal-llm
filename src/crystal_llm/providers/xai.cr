# ported from lib/ruby_llm/providers/xai.rb @ ruby_llm 2.3.0
require "json"
require "../protocols/chat_completions"
require "../protocols/responses"
require "../protocols/xai/files"
require "../protocols/xai/collections"
require "../protocols/xai/voices"
require "./xai/capabilities"
require "./xai/chat_completions"
require "./xai/responses"

# The options `register` defines at runtime in ruby_llm.
class CrystalLLM::Configuration
  nilable_string_option xai_api_key
  nilable_string_option xai_api_base
  nilable_string_option xai_management_api_key
  nilable_string_option xai_protocol
end

module CrystalLLM
  module Providers
    # xAI API integration
    class XAI < Provider
      protocol :responses, XAI::Responses
      protocol :chat_completions, XAI::ChatCompletions, batches: XAI::ChatCompletions::Batches
      protocol :files, Protocols::XAI::Files
      protocol :vector_stores, Protocols::XAI::Collections
      protocol :voices, Protocols::XAI::Voices

      MANAGEMENT_API_BASE = "https://management-api.x.ai/v1"

      @management_connection : Transport::Connection? = nil

      def api_base : String
        configured_api_base("xai_api_base", "https://api.x.ai/v1", endpoints: Protocols::ChatCompletions::ENDPOINT_PATHS)
      end

      def headers : Hash(String, String)
        {
          "Authorization" => "Bearer #{@config.xai_api_key}",
        }
      end

      def account_identity : String?
        account_digest(api_base, @config.xai_api_key)
      end

      # Collections are managed through the Management API, which takes a
      # management key in place of the API key.
      #
      # :nodoc:
      def management_connection : Transport::Connection
        if @config.xai_management_api_key.presence.nil?
          raise ConfigurationError.new("xAI collections require config.xai_management_api_key")
        end

        @management_connection ||= begin
          signer = ->(_env : Transport::Env) do
            {"Authorization" => "Bearer #{@config.xai_management_api_key}"} of String => String?
          end
          Transport::Connection.new(self, @config, api_base: management_api_base, signer: signer)
        end
      end

      private def management_api_base : String
        MANAGEMENT_API_BASE
      end

      # :nodoc:
      def self.open_telemetry_name : String
        "x_ai"
      end

      # :nodoc:
      def self.models_dev_provider_ids : Array(String)
        %w[xai]
      end

      def self.capabilities : CapabilityAugmenter?
        XAI::Capabilities
      end

      def self.configuration_options : Array(String)
        %w[xai_api_key xai_api_base xai_management_api_key]
      end

      def self.configuration_requirements : Array(String)
        %w[xai_api_key]
      end

      private def batch_protocol : Protocol.class
        batch_protocol_for_name("chat_completions") || super
      end
    end
  end

  Provider.register :xai, Providers::XAI
end
