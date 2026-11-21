# ported from lib/ruby_llm/providers/vertexai/mistral.rb @ ruby_llm 2.2.3
require "json"
require "../../protocols/chat_completions"
require "../mistral"

module CrystalLLM
  module Providers
    class VertexAI < Provider
      # Mistral's models speak their own dialect of Chat Completions over Vertex AI
      # rawPredict endpoints. We reuse Mistral's dialect wholesale and only swap the URLs.
      class Mistral < Protocols::ChatCompletions
        include Providers::Mistral::Chat
        include Providers::Mistral::Embeddings
        include Providers::Mistral::Media
        include Providers::Mistral::Models
        include Providers::Mistral::OCR

        # The Mistral model families Vertex AI serves directly. Shared by the
        # registry (which models to list) and protocol_for (where to route them).
        MODELS = /\A(mistral|ministral|codestral|magistral|mathstral|pixtral|devstral|voxtral)/

        def completion_url : String
          "#{vertexai.model_path(request_model.id, publisher: "mistralai")}:rawPredict"
        end

        def stream_url : String
          "#{vertexai.model_path(request_model.id, publisher: "mistralai")}:streamRawPredict"
        end

        def ocr_url : String
          completion_url
        end

        private def vertexai : Providers::VertexAI
          (@provider.as?(Providers::VertexAI) || raise ArgumentError.new("#{self.class} needs a Vertex AI provider"))
        end
      end
    end
  end
end
