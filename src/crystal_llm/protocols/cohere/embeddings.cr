# ported from lib/ruby_llm/protocols/cohere/embeddings.rb @ ruby_llm 2.2.3
require "json"

module CrystalLLM
  module Protocols
    class Cohere < Protocol
      # Embeddings methods for the Cohere v2 API integration.
      #
      # Divergence from ruby_llm: a response without float embeddings has no
      # vectors, where ruby_llm builds an Embedding with nil.
      module Embeddings
        DEFAULT_INPUT_TYPE = "search_document"

        def embedding_url(*, model : String?) : String
          "v2/embed"
        end

        def rejected_options(operation : String) : Array(String)
          operation == "embed" ? %w[title] : super
        end

        def render_embedding_payload(text : EmbeddingInput, *, model : String?, dimensions : Int32?,
                                     task_type : String? = nil, title : String? = nil,
                                     with attachments : Array(Attachment) = [] of Attachment,
                                     provider_options : Payload = Payload.new) : Payload
          image_only = !attachments.empty? && separate_image_embeddings?(model)
          payload = compact(json(
            model: model,
            input_type: task_type || (image_only ? "image" : DEFAULT_INPUT_TYPE),
            embedding_types: ["float"],
            output_dimension: dimensions
          ))

          payload.merge!(image_only ? image_embedding_inputs(text, attachments) : embedding_inputs(text, attachments))
          Support::Utils.deep_merge(payload, provider_options)
        end

        def embedding_media? : Bool
          true
        end

        def parse_embedding_response(response : Transport::Response, *, model : String?,
                                     text : EmbeddingInput) : Embedding
          data = response.body
          rows = Support::JSONValue.dig?(data, "embeddings", "float").try(&.as_a?) || [] of JSON::Any
          vectors = rows.map do |row|
            (row.as_a? || [] of JSON::Any).compact_map { |value| Support::JSONValue.float?(value) }
          end
          billed = Support::JSONValue.dig?(data, "meta", "billed_units")

          Embedding.new(vectors: vectors.size == 1 && !text.is_a?(Array) ? vectors.first : vectors, model: model,
            input_tokens: Support::JSONValue.integer?(Support::JSONValue.dig?(billed, "input_tokens")))
        end

        # :nodoc:
        private def separate_image_embeddings?(model : String?) : Bool
          %w[embed-english-v3.0 embed-multilingual-v3.0].includes?(model)
        end

        # :nodoc:
        private def image_embedding_inputs(text : EmbeddingInput, attachments : Array(Attachment)) : Payload
          unless text.nil? || text == ""
            raise ArgumentError.new("Cohere Embed v3 accepts text or images, not both")
          end

          images = attachments.map do |attachment|
            raise UnsupportedAttachmentError.new(attachment.mime_type) unless attachment.image?

            "data:#{attachment.mime_type};base64,#{attachment.encoded}"
          end
          json(images: images)
        end

        # embed-v4 takes mixed text and images as `inputs`; text-only requests
        # keep using the simpler `texts` array every Embed model accepts.
        private def embedding_inputs(text : EmbeddingInput, attachments : Array(Attachment)) : Payload
          if attachments.empty?
            texts = case text
                    in Array(String) then text
                    in String        then [text]
                    in Nil           then [] of String
                    end
            return json(texts: texts)
          end

          raise ArgumentError.new("embed one text at a time when embedding attachments") if text.is_a?(Array)

          json(inputs: [{content: Media.render_content(text, attachments)}])
        end
      end
    end
  end
end
