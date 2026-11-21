# ported from lib/ruby_llm/protocols/gemini/embeddings.rb @ ruby_llm 2.2.3
require "json"
require "./media"

module CrystalLLM
  module Protocols
    class Gemini < Protocol
      # Embeddings methods for the Gemini API integration.
      module Embeddings
        def embedding_url(*, model : String?) : String
          "models/#{model}:batchEmbedContents"
        end

        def render_embedding_payload(text : EmbeddingInput, *, model : String?, dimensions : Int32?,
                                     task_type : String? = nil, title : String? = nil,
                                     with attachments : Array(Attachment) = [] of Attachment,
                                     provider_options : Payload = Payload.new) : Payload
          requests = if !attachments.empty?
                       if text.is_a?(Array)
                         raise ArgumentError.new("embed one text at a time when embedding attachments")
                       end

                       [media_embedding_payload(text, attachments, model: model, dimensions: dimensions,
                         task_type: task_type, title: title)]
                     else
                       texts = text.is_a?(Array) ? text : [text]
                       texts.map do |item|
                         single_embedding_payload(item, model: model, dimensions: dimensions, task_type: task_type,
                           title: title)
                       end
                     end

          Support::Utils.deep_merge(json(requests: requests), provider_options)
        end

        def embedding_media? : Bool
          true
        end

        # One text renders as its own request, the shape a batch takes.
        def render_embedding(text : EmbeddingInput, *, model : String?, dimensions : Int32? = nil,
                             task_type : String? = nil, title : String? = nil,
                             provider_options : Payload = Payload.new) : Payload
          payload = render_embedding_payload(text, model: model, dimensions: dimensions, task_type: task_type,
            title: title, provider_options: provider_options)
          return payload if text.is_a?(Array)

          payload["requests"]?.try(&.as_a?).try(&.first?).try(&.as_h?) || payload
        end

        def parse_embedding_response(response : Transport::Response, *, model : String?,
                                     text : EmbeddingInput) : Embedding
          vectors = json_list(dig(response.body, "embeddings")).map do |embedding|
            json_list(dig(embedding, "values")).map { |value| value.as_f? || value.as_i64.to_f64 }
          end
          input_tokens = Support::JSONValue.integer?(dig(response.body, "usageMetadata", "promptTokenCount"))

          if vectors.size == 1 && !text.is_a?(Array)
            Embedding.new(vectors: vectors.first, model: model, input_tokens: input_tokens)
          else
            Embedding.new(vectors: vectors, model: model, input_tokens: input_tokens)
          end
        end

        private def single_embedding_payload(text : String?, *, model : String?, dimensions : Int32?,
                                             task_type : String? = nil,
                                             title : String? = nil) : Hash(String, JSON::Any)
          embedding_payload([Media.render_text(text.to_s)], model: model, dimensions: dimensions,
            task_type: task_type, title: title)
        end

        private def media_embedding_payload(text : String?, attachments : Array(Attachment), *, model : String?,
                                            dimensions : Int32?, task_type : String? = nil,
                                            title : String? = nil) : Hash(String, JSON::Any)
          embedding_payload(Media.render_content(text, attachments), model: model, dimensions: dimensions,
            task_type: task_type, title: title)
        end

        private def embedding_payload(parts : Array(Media::Part), *, model : String?, dimensions : Int32?,
                                      task_type : String?, title : String?) : Hash(String, JSON::Any)
          compact(json(
            model: "models/#{model}",
            content: {parts: parts},
            outputDimensionality: dimensions,
            taskType: task_type,
            title: title
          ))
        end
      end
    end
  end
end
