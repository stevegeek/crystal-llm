# ported from lib/ruby_llm/providers/deepseek.rb @ ruby_llm 2.3.0
require "../protocols/chat_completions"
require "../protocols/deepseek/files"
require "../protocols/deepseek/web"
require "./deepseek/capabilities"
require "./deepseek/chat"
require "./deepseek/responses"

# The options `register` defines at runtime in ruby_llm.
class CrystalLLM::Configuration
  nilable_string_option deepseek_api_key
  nilable_string_option deepseek_api_base
  nilable_string_option deepseek_protocol
end

module CrystalLLM
  module Providers
    # DeepSeek API integration.
    class DeepSeek < Provider
      # DeepSeek's dialect of the Chat Completions API.
      class ChatCompletions < Protocols::ChatCompletions
        include Providers::DeepSeek::Chat
      end

      protocol :chat_completions, DeepSeek::ChatCompletions
      protocol :responses, DeepSeek::Responses
      protocol :files, Protocols::DeepSeek::Files
      protocol :web, Protocols::DeepSeek::Web

      def api_base : String
        configured_api_base("deepseek_api_base", "https://api.deepseek.com",
          endpoints: Protocols::ChatCompletions::ENDPOINT_PATHS)
      end

      def headers : Hash(String, String)
        {"Authorization" => "Bearer #{@config.deepseek_api_key}"}
      end

      def account_identity : String?
        account_digest(api_base, @config.deepseek_api_key)
      end

      # :nodoc:
      def self.models_dev_provider_ids : Array(String)
        %w[deepseek]
      end

      def self.capabilities : CapabilityAugmenter?
        DeepSeek::Capabilities
      end

      def self.configuration_options : Array(String)
        %w[deepseek_api_key deepseek_api_base]
      end

      def self.configuration_requirements : Array(String)
        %w[deepseek_api_key]
      end
    end
  end

  Provider.register :deepseek, Providers::DeepSeek
end
