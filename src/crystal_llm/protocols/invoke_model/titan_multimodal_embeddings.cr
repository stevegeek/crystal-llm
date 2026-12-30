# ported from lib/ruby_llm/protocols/invoke_model/titan_multimodal_embeddings.rb @ ruby_llm 2.3.0
require "json"

module CrystalLLM
  module Protocols
    class InvokeModel < Protocol
      # Amazon Titan multimodal embedding models over Bedrock InvokeModel.
      class TitanMultimodalEmbeddings < InvokeModel
        def embed(text : EmbeddingInput, *, model : String?, dimensions : Int32?, task_type : String? = nil,
                  title : String? = nil, with sources = nil, provider_options : Payload = Payload.new) : Embedding
          image = embedding_image(embedding_attachments(text, sources))
          track_usage("embedding") do
            responses = embedding_texts(text).map do |value|
              payload = render_embedding_payload(value, model: model, dimensions: dimensions,
                with: image ? [image] : [] of Attachment, provider_options: provider_options)
              signed_post(embedding_url(model: model), payload).tap { |response| record_embedding_attempt(response) }
            end

            parse_single_embedding_responses(responses, model: model, text: text)
          end
        end

        # *with* holds the one image to embed, if any.
        def render_embedding_payload(text : EmbeddingInput, *, model : String?, dimensions : Int32?,
                                     task_type : String? = nil, title : String? = nil,
                                     with attachments : Array(Attachment) = [] of Attachment,
                                     provider_options : Payload = Payload.new) : Payload
          payload = Payload.new
          payload["inputText"] = JSON::Any.new(text.to_s) unless text.nil? || text.to_s.empty?
          attachments.first?.try { |image| payload["inputImage"] = JSON::Any.new(image.encoded) }
          payload["embeddingConfig"] = json_value({outputEmbeddingLength: dimensions}) if dimensions

          deep_merge_provider_options(payload, provider_options)
        end

        private def embedding_image(attachments : Array(Attachment)) : Attachment?
          attachment = single_embedding_attachment(attachments, "Titan Multimodal Embeddings")
          raise UnsupportedAttachmentError.new(attachment.mime_type) if attachment && !attachment.image?

          attachment
        end
      end
    end
  end
end
