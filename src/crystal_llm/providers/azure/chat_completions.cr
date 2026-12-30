# ported from lib/ruby_llm/providers/azure/chat_completions.rb @ ruby_llm 2.3.0
require "../../protocols/chat_completions"
require "./audio"
require "./chat"
require "./embeddings"
require "./images"
require "./media"
require "./models"
require "./moderation"
require "./videos"

module CrystalLLM
  module Providers
    class Azure < Provider
      # Azure's dialect of the Chat Completions API. Endpoints depend on how
      # the configured api_base is shaped (deployment, resource, or openai/v1).
      class ChatCompletions < Protocols::ChatCompletions
        include Providers::Azure::Chat
        include Providers::Azure::Embeddings
        include Providers::Azure::Media
        include Providers::Azure::Models
        include Providers::Azure::Videos
        include Providers::Azure::Images
        include Providers::Azure::Audio
        include Providers::Azure::Moderation

        # *kind* is "chat", "embeddings", or "models".
        def azure_endpoint(kind : String | Symbol) : String
          parts = azure_base_parts

          case kind.to_s
          when "chat"
            chat_endpoint(parts)
          when "embeddings"
            embeddings_endpoint(parts)
          when "models"
            models_endpoint(parts)
          else
            raise ArgumentError.new("Unknown Azure endpoint kind: #{kind.inspect}")
          end
        end

        private def azure_base_parts : Providers::Azure::BaseParts
          @provider.as(Providers::Azure).azure_base_parts
        end

        private def chat_endpoint(parts : Providers::Azure::BaseParts) : String
          case parts.mode
          when "chat_endpoint"
            ""
          when "deployment_base"
            with_api_version("chat/completions", parts.version || Providers::Azure::DEFAULT_CHAT_API_VERSION)
          when "openai_v1_base"
            with_api_version("chat/completions", parts.version)
          else
            with_api_version("models/chat/completions", parts.version || Providers::Azure::DEFAULT_CHAT_API_VERSION)
          end
        end

        private def embeddings_endpoint(parts : Providers::Azure::BaseParts) : String
          case parts.mode
          when "deployment_base"
            with_api_version("embeddings", parts.version || Providers::Azure::DEFAULT_EMBEDDINGS_API_VERSION)
          when "openai_v1_base"
            with_api_version("embeddings", parts.version)
          else
            "#{parts.root}/openai/v1/embeddings"
          end
        end

        private def models_endpoint(parts : Providers::Azure::BaseParts) : String
          case parts.mode
          when "openai_v1_base"
            with_api_version("models", parts.version || Providers::Azure::DEFAULT_MODELS_API_VERSION)
          else
            "#{parts.root}/openai/v1/models?api-version=" \
            "#{parts.version || Providers::Azure::DEFAULT_MODELS_API_VERSION}"
          end
        end

        private def with_api_version(path : String, version : String?) : String
          return path unless version

          separator = path.includes?('?') ? '&' : '?'
          "#{path}#{separator}api-version=#{version}"
        end
      end
    end
  end
end

require "./chat_completions/batches"
