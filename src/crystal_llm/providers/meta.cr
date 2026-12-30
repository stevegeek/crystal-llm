# ported from lib/ruby_llm/providers/meta.rb @ ruby_llm 2.3.0
require "../protocols/responses"
require "../protocols/openai/files"
require "../protocols/meta/transcription"
require "./meta/responses"

# The options `register` defines at runtime in ruby_llm.
class CrystalLLM::Configuration
  nilable_string_option meta_api_key
  nilable_string_option meta_api_base
  nilable_string_option meta_protocol
end

module CrystalLLM
  module Providers
    # Meta Model API integration for the Muse models.
    class Meta < Provider
      protocol :responses, Meta::Responses
      protocol :files, Protocols::OpenAI::Files

      def api_base : String
        configured_api_base("meta_api_base", "https://api.meta.ai/v1",
          endpoints: Protocols::ChatCompletions::ENDPOINT_PATHS)
      end

      def headers : Hash(String, String)
        {"Authorization" => "Bearer #{@config.meta_api_key}"}
      end

      def account_identity : String?
        account_digest(api_base, @config.meta_api_key)
      end

      # :nodoc:
      def self.models_dev_provider_ids : Array(String)
        %w[meta]
      end

      def self.configuration_options : Array(String)
        %w[meta_api_key meta_api_base]
      end

      def self.configuration_requirements : Array(String)
        %w[meta_api_key]
      end
    end
  end

  Provider.register :meta, Providers::Meta
end
