# ported from lib/ruby_llm/providers/hetzner.rb @ ruby_llm 2.3.0
require "../protocols/chat_completions"
require "../protocols/anthropic"
require "./hetzner/anthropic"
require "./hetzner/chat"

# The options `register` defines at runtime in ruby_llm.
class CrystalLLM::Configuration
  nilable_string_option hetzner_api_key
  nilable_string_option hetzner_api_base
  nilable_string_option hetzner_protocol
end

module CrystalLLM
  module Providers
    # Hetzner Inference API integration.
    class Hetzner < Provider
      # Hetzner's dialect of the Chat Completions API.
      class ChatCompletions < Protocols::ChatCompletions
        include Providers::Hetzner::Chat
      end

      protocol :chat_completions, Hetzner::ChatCompletions

      # Hetzner counts tokens only on its Anthropic-compatible route,
      # whichever protocol the chat itself runs on. Its cache takes no
      # request option, so the count renders no cache markers.
      #
      # :nodoc:
      def count_tokens(messages : Array(Message), *, model : Model, tools : Hash(String, Tool) = {} of String => Tool,
                       tool_prefs : Protocol::Payload? = nil, thinking : Thinking::Config? = nil,
                       schema : Protocol::Payload? = nil, citations : Bool = false, caching : Protocol::Caching = nil,
                       protocol : String | Symbol | Nil = nil) : Int64
        Hetzner::Anthropic.new(self, model).count_tokens(messages, tools: tools, tool_prefs: tool_prefs,
          thinking: thinking, schema: schema, citations: citations, caching: false)
      end

      def api_base : String
        configured_api_base("hetzner_api_base", "https://inference.hetzner.com/v1",
          endpoints: Protocols::ChatCompletions::ENDPOINT_PATHS)
      end

      def headers : Hash(String, String)
        {"Authorization" => "Bearer #{@config.hetzner_api_key}"}
      end

      # :nodoc:
      def self.models_dev_provider_ids : Array(String)
        %w[hetzner]
      end

      def self.configuration_options : Array(String)
        %w[hetzner_api_key hetzner_api_base]
      end

      def self.configuration_requirements : Array(String)
        %w[hetzner_api_key]
      end

      # Returns `true`: model ids are accepted as given, so models Hetzner
      # adds work before the registry lists them. Call
      # `CrystalLLM.models.refresh` to pull the live catalog.
      def self.assume_models_exist? : Bool
        true
      end
    end
  end

  Provider.register :hetzner, Providers::Hetzner
end
