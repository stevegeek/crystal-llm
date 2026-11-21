# ported from lib/ruby_llm/providers/vertexai/embed_content.rb @ ruby_llm 2.2.3
require "json"
require "../../protocols/gemini"

module CrystalLLM
  module Providers
    class VertexAI < Provider
      # Gemini Embedding 2 over Vertex AI's single-content embedding endpoint.
      class EmbedContent < Protocols::Gemini
        def embedding_url(*, model : String?) : String
          "#{(@provider.as?(Providers::VertexAI) || raise ArgumentError.new("#{self.class} needs a Vertex AI provider")).model_path(model)}:embedContent"
        end

        def render_embedding(text : EmbeddingInput, *, model : String?, dimensions : Int32? = nil,
                             task_type : String? = nil, title : String? = nil,
                             provider_options : Payload = Payload.new) : Payload
          return super unless text.is_a?(Array)

          requests = text.map do |value|
            render_embedding_payload(value, model: model, dimensions: dimensions, task_type: task_type, title: title,
              provider_options: provider_options)
          end
          json(requests: requests)
        end

        def render_embedding_payload(text : EmbeddingInput, *, model : String?, dimensions : Int32?,
                                     task_type : String? = nil, title : String? = nil,
                                     with attachments : Array(Attachment) = [] of Attachment,
                                     provider_options : Payload = Payload.new) : Payload
          if text.is_a?(Array) && text.size != 1
            raise ArgumentError.new("Vertex AI embedContent accepts one text at a time")
          end
          raise ArgumentError.new("#{model} takes task instructions and titles in the text") if task_type || title

          content = text.is_a?(Array) ? text.first : text
          payload = compact(json(
            content: {parts: Protocols::Gemini::Media.render_content(content, attachments)},
            outputDimensionality: dimensions
          ))
          Support::Utils.deep_merge(payload, provider_options)
        end

        def parse_embedding_response(response : Transport::Response, *, model : String?,
                                     text : EmbeddingInput) : Embedding
          vectors = json_list(dig(response.body, "embedding", "values"))
          raise Error.new("Vertex AI returned no embedding", response: response) if vectors.empty?

          vector = vectors.map { |value| value.as_f? || value.as_i64.to_f64 }
          input_tokens = Support::JSONValue.integer?(dig(response.body, "usageMetadata", "promptTokenCount"))
          if text.is_a?(Array)
            Embedding.new(vectors: [vector], model: model, input_tokens: input_tokens)
          else
            Embedding.new(vectors: vector, model: model, input_tokens: input_tokens)
          end
        end
      end
    end
  end
end
