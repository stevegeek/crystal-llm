# ported from lib/ruby_llm/providers/vertexai/embeddings.rb @ ruby_llm 2.2.3
require "json"

module CrystalLLM
  module Providers
    class VertexAI < Provider
      # Embeddings methods for the Vertex AI implementation
      #
      # Divergence from ruby_llm: an embedding without vectors (no
      # predictions in the response) holds an empty list, where ruby_llm
      # holds nil.
      module Embeddings
        def embedding_url(*, model : String?) : String
          "#{vertexai.model_path(model)}:predict"
        end

        def embedding_media? : Bool
          false
        end

        def render_embedding_payload(text : Protocol::EmbeddingInput, *, model : String?, dimensions : Int32?,
                                     task_type : String? = nil, title : String? = nil,
                                     with attachments : Array(Attachment) = [] of Attachment,
                                     provider_options : Protocol::Payload = Protocol::Payload.new) : Protocol::Payload
          texts = text.is_a?(Array) ? text : [text]
          instances = texts.map { |item| compact(json(content: item.to_s, task_type: task_type, title: title)) }
          payload = json(instances: instances)
          payload["parameters"] = json_value({outputDimensionality: dimensions}) if dimensions

          Support::Utils.deep_merge(payload, provider_options)
        end

        def parse_embedding_response(response : Transport::Response, *, model : String?,
                                     text : Protocol::EmbeddingInput) : Embedding
          predictions = Support::JSONValue.dig?(response.body, "predictions").try(&.as_a?)
          vectors = (predictions || [] of JSON::Any).map do |prediction|
            json_list(dig(prediction, "embeddings", "values")).map { |value| value.as_f? || value.as_i64.to_f64 }
          end
          input_tokens = embedding_input_tokens(predictions)

          if vectors.size == 1 && !text.is_a?(Array)
            Embedding.new(vectors: vectors.first, model: model, input_tokens: input_tokens)
          else
            Embedding.new(vectors: vectors, model: model, input_tokens: input_tokens)
          end
        end

        private def embedding_input_tokens(predictions : Array(JSON::Any)?) : Int64?
          counts = (predictions || [] of JSON::Any).compact_map do |prediction|
            Support::JSONValue.integer?(dig(prediction, "embeddings", "statistics", "token_count"))
          end
          counts.sum unless counts.empty?
        end
      end
    end
  end
end
