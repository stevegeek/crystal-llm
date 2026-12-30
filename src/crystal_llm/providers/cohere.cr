# ported from lib/ruby_llm/providers/cohere.rb @ ruby_llm 2.3.0
require "../protocols/cohere"

# The options `register` defines at runtime in ruby_llm.
class CrystalLLM::Configuration
  nilable_string_option cohere_api_key
  nilable_string_option cohere_api_base
  nilable_string_option cohere_protocol
end

module CrystalLLM
  module Providers
    # Cohere API integration.
    class Cohere < Provider
      protocol :cohere, Protocols::Cohere
      protocol :files, Protocols::Cohere::Datasets

      def api_base : String
        configured_api_base("cohere_api_base", "https://api.cohere.com", endpoints: /\/v2\/(?:chat|embed|rerank)\z/)
      end

      def headers : Hash(String, String)
        {
          "Authorization" => "Bearer #{@config.cohere_api_key}",
        }
      end

      # :nodoc:
      def self.models_dev_provider_ids : Array(String)
        %w[cohere]
      end

      def self.configuration_options : Array(String)
        %w[cohere_api_key cohere_api_base]
      end

      def self.configuration_requirements : Array(String)
        %w[cohere_api_key]
      end
    end
  end

  Provider.register :cohere, Providers::Cohere
end
