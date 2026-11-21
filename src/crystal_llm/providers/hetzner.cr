# ported from lib/ruby_llm/providers/hetzner.rb @ ruby_llm 2.2.3
require "../protocols/chat_completions"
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

      # Returns `true`: Hetzner Inference is experimental and changes its
      # model selection faster than the registry tracks it, so model ids
      # are accepted as given. Call `CrystalLLM.models.refresh` to pull the
      # live catalog.
      def self.assume_models_exist? : Bool
        true
      end
    end
  end

  Provider.register :hetzner, Providers::Hetzner
end
