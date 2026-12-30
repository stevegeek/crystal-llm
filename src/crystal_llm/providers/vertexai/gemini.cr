# ported from lib/ruby_llm/providers/vertexai/gemini.rb @ ruby_llm 2.3.0
require "json"
require "../../protocols/gemini"
require "./embeddings"
require "./models"
require "./videos"

module CrystalLLM
  module Providers
    class VertexAI < Provider
      # The Gemini protocol over Vertex AI endpoints.
      #
      # Divergence from ruby_llm: the image endpoint is built for the model
      # the image request is for (`image_model_id`), where ruby_llm reads the
      # protocol's model, which its image requests set to that id.
      class Gemini < Protocols::Gemini
        include VertexAI::Embeddings
        include VertexAI::Models
        include VertexAI::Videos

        SERVER_TOOL_ALIASES = begin
          aliases = Protocols::Gemini::SERVER_TOOL_ALIASES.dup
          aliases["file_search"] = ->(options : Hash(String, JSON::Any)) do
            {"tool" => JSON::Any.new({"retrieval" => JSON::Any.new({"vertexAiSearch" => JSON::Any.new(options)})})}
          end
          aliases
        end

        def server_tool_aliases : CrystalLLM::Tools::ProviderTools::Aliases?
          SERVER_TOOL_ALIASES
        end

        def completion_url : String
          "#{vertexai.model_path(request_model.id)}:generateContent"
        end

        def stream_url : String
          "#{vertexai.model_path(request_model.id)}:streamGenerateContent?alt=sse"
        end

        def count_tokens_url : String
          "#{vertexai.model_path(request_model.id)}:countTokens"
        end

        def render_count_tokens_payload(messages : Array(Message), *, tools : ToolSet, model : Model,
                                        tool_prefs : Payload? = nil, thinking : Thinking::Config? = nil,
                                        schema : Payload? = nil, citations : Bool = false,
                                        caching : Caching = nil) : Payload
          count_tokens_request(messages, tools: tools, model: model, tool_prefs: tool_prefs, thinking: thinking,
            schema: schema, citations: citations, caching: caching)
        end

        def caches_url : String
          "#{vertexai.location_path}/cachedContents"
        end

        def cache_name(name : String | CachedContent) : String
          name = name.name if name.is_a?(CachedContent)
          name.includes?('/') ? name : "#{caches_url}/#{name}"
        end

        def images_url(*, with attachments : Array(Attachment)? = nil, mask : Attachment? = nil) : String
          id = image_model_id

          "#{vertexai.model_path(id)}:#{image_endpoint_action(id)}"
        end

        def speech_url(*, model : String?) : String
          "#{vertexai.model_path(model)}:generateContent"
        end

        private def cache_model_name(model_id : String?) : String
          vertexai.model_path(model_id)
        end

        private def transcription_url(model : String?) : String
          "#{vertexai.model_path(model)}:generateContent"
        end

        private def vertexai : Providers::VertexAI
          (@provider.as?(Providers::VertexAI) || raise ArgumentError.new("#{self.class} needs a Vertex AI provider"))
        end
      end
    end
  end
end
