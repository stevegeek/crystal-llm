# ported from lib/ruby_llm/providers/zai.rb @ ruby_llm 2.3.0
require "../protocols/chat_completions"
require "../protocols/zai/files"
require "../protocols/zai/web"
require "./zai/chat"
require "./zai/ocr"
require "./zai/token_counting"
require "./zai/videos"

# The options `register` defines at runtime in ruby_llm.
class CrystalLLM::Configuration
  nilable_string_option zai_api_key
  nilable_string_option zai_api_base
  nilable_string_option zai_protocol
end

module CrystalLLM
  module Providers
    # Z.ai API integration for Zhipu's GLM models.
    class ZAI < Provider
      # Z.ai's dialect of the Chat Completions API.
      class ChatCompletions < Protocols::ChatCompletions
        include Providers::ZAI::Chat
        include Providers::ZAI::OCR
        include Providers::ZAI::TokenCounting
        include Providers::ZAI::Videos

        def server_tool_aliases : CrystalLLM::Tools::ProviderTools::Aliases?
          Providers::ZAI::Chat::SERVER_TOOL_ALIASES
        end

        private def provider_file_references? : Bool
          true
        end

        # Z.ai reads a PDF only through its Files API, so any inline PDF is
        # uploaded, not just a large one.
        private def default_large_file_upload_threshold : Float64
          0.0
        end

        # Only the GLM-5.3-Flash series accepts a file_id.
        private def provider_file_attachable?(attachment : Attachment) : Bool
          attachment.pdf? && Providers::ZAI::Chat.reads_files?(@model)
        end
      end

      protocol :chat_completions, ZAI::ChatCompletions
      protocol :files, Protocols::ZAI::Files
      protocol :web, Protocols::ZAI::Web

      def api_base : String
        configured_api_base("zai_api_base", "https://api.z.ai/api/paas/v4",
          endpoints: Protocols::ChatCompletions::ENDPOINT_PATHS)
      end

      def headers : Hash(String, String)
        {"Authorization" => "Bearer #{@config.zai_api_key}"}
      end

      def account_identity : String?
        account_digest(api_base, @config.zai_api_key)
      end

      # :nodoc:
      def self.models_dev_provider_ids : Array(String)
        %w[zai]
      end

      def self.configuration_options : Array(String)
        %w[zai_api_key zai_api_base]
      end

      def self.configuration_requirements : Array(String)
        %w[zai_api_key]
      end
    end
  end

  Provider.register :zai, Providers::ZAI
end
