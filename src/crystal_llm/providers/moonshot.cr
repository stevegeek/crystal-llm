# ported from lib/ruby_llm/providers/moonshot.rb @ ruby_llm 2.3.0
require "../protocols/chat_completions"
require "../protocols/moonshot/files"
require "../protocols/moonshot/web"
require "./moonshot/capabilities"
require "./moonshot/chat"
require "./moonshot/documents"
require "./moonshot/responses"

# The options `register` defines at runtime in ruby_llm.
class CrystalLLM::Configuration
  nilable_string_option moonshot_api_key
  nilable_string_option moonshot_api_base
  nilable_string_option moonshot_protocol
end

module CrystalLLM
  module Providers
    # Moonshot AI API integration for the Kimi models.
    class Moonshot < Provider
      # Moonshot's dialect of the Chat Completions API.
      class ChatCompletions < Protocols::ChatCompletions
        include Providers::Moonshot::Chat
        include Providers::Moonshot::Documents
      end

      protocol :chat_completions, Moonshot::ChatCompletions, batches: Protocols::ChatCompletions::Batches
      protocol :responses, Moonshot::Responses
      protocol :files, Protocols::Moonshot::Files
      protocol :web, Protocols::Moonshot::Web

      def api_base : String
        configured_api_base("moonshot_api_base", "https://api.moonshot.ai/v1",
          endpoints: Protocols::ChatCompletions::ENDPOINT_PATHS)
      end

      def headers : Hash(String, String)
        {"Authorization" => "Bearer #{@config.moonshot_api_key}"}
      end

      def account_identity : String?
        account_digest(api_base, @config.moonshot_api_key)
      end

      def batch_cost_multiplier(*, model : Model, component : Cost::Component) : Float64?
        0.6
      end

      # :nodoc:
      def self.open_telemetry_name : String
        "moonshot_ai"
      end

      # :nodoc:
      def self.models_dev_provider_ids : Array(String)
        %w[moonshotai]
      end

      def self.capabilities : CapabilityAugmenter?
        Moonshot::Capabilities
      end

      def self.configuration_options : Array(String)
        %w[moonshot_api_key moonshot_api_base]
      end

      def self.configuration_requirements : Array(String)
        %w[moonshot_api_key]
      end
    end
  end

  Provider.register :moonshot, Providers::Moonshot
end
