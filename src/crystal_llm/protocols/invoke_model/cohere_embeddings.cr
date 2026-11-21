# ported from lib/ruby_llm/protocols/invoke_model/cohere_embeddings.rb @ ruby_llm 2.2.3
require "json"
require "../cohere"

module CrystalLLM
  module Protocols
    class InvokeModel < Protocol
      # Cohere embedding models over Bedrock InvokeModel.
      class CohereEmbeddings < InvokeModel
        def rejected_options(operation : String) : Array(String)
          operation == "embed" ? %w[title] : super
        end

        def embed(text : EmbeddingInput, *, model : String?, dimensions : Int32?, task_type : String? = nil,
                  title : String? = nil, with sources = nil, provider_options : Payload = Payload.new) : Embedding
          attachments = embedding_attachments(text, sources)
          track_usage("embedding") do
            payload = render_embedding_payload(text, model: model, dimensions: dimensions, task_type: task_type,
              with: attachments, provider_options: provider_options)
            response = signed_post(embedding_url(model: model), payload)

            parse_embedding_response(response, model: model, text: text)
          end
        end

        def render_embedding_payload(text : EmbeddingInput, *, model : String?, dimensions : Int32?,
                                     task_type : String? = nil, title : String? = nil,
                                     with attachments : Array(Attachment) = [] of Attachment,
                                     provider_options : Payload = Payload.new) : Payload
          payload = json(input_type: task_type || "search_document")
          payload.merge!(attachments.empty? ? text_embedding_inputs(text) : media_embedding_inputs(text, attachments))
          payload["output_dimension"] = JSON::Any.new(dimensions.to_i64) if dimensions

          deep_merge_provider_options(payload, provider_options)
        end

        def parse_embedding_response(response : Transport::Response, *, model : String?,
                                     text : EmbeddingInput) : Embedding
          embeddings = Support::JSONValue.dig?(response.body, "embeddings")
          if by_type = embeddings.try(&.as_h?)
            embeddings = by_type["float"]? || by_type.values.first?
          end
          vectors = (embeddings.try(&.as_a?) || [] of JSON::Any).map { |vector| embedding_vector(vector) || Embedding::Vector.new }
          result : Embedding::Vector | Array(Embedding::Vector) = if text.is_a?(Array)
            aligned_vectors(vectors, text, response)
          else
            vectors.first? || Embedding::Vector.new
          end

          Embedding.new(vectors: result, model: model,
            input_tokens: response.headers["x-amzn-bedrock-input-token-count"]?.try(&.to_i64?))
        end

        private def text_embedding_inputs(text : EmbeddingInput) : Payload
          texts = text.is_a?(Array) ? text : [text.to_s].reject(&.empty?)
          texts.empty? ? Payload.new : json(texts: texts)
        end

        private def media_embedding_inputs(text : EmbeddingInput, attachments : Array(Attachment)) : Payload
          content = Protocols::Cohere::Media.render_content(text.to_s.empty? ? nil : text.to_s, attachments)
          json(inputs: [{content: content}], embedding_types: ["float"])
        end

        private def aligned_vectors(vectors : Array(Embedding::Vector), text : Array(String),
                                    response : Transport::Response) : Array(Embedding::Vector)
          return vectors if text.empty? || vectors.size == text.size

          raise Error.new("Expected #{text.size} embeddings, got #{vectors.size}", response: response)
        end
      end
    end
  end
end
