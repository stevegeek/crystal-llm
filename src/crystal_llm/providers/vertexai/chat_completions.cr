# ported from lib/ruby_llm/providers/vertexai/chat_completions.rb @ ruby_llm 2.2.3
require "json"
require "../../protocols/chat_completions"

module CrystalLLM
  module Providers
    class VertexAI < Provider
      # MaaS models (publisher-prefixed ids like meta/llama-3.3-70b-instruct-maas)
      # speak Chat Completions through Vertex AI's OpenAI-compatible endpoint.
      class ChatCompletions < Protocols::ChatCompletions
        def completion_url : String
          "#{vertexai.location_path}/endpoints/openapi/chat/completions"
        end

        private def vertexai : Providers::VertexAI
          (@provider.as?(Providers::VertexAI) || raise ArgumentError.new("#{self.class} needs a Vertex AI provider"))
        end
      end
    end
  end
end
