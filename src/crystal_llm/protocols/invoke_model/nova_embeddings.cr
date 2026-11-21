# ported from lib/ruby_llm/protocols/invoke_model/nova_embeddings.rb @ ruby_llm 2.2.3
require "json"

module CrystalLLM
  module Protocols
    class InvokeModel < Protocol
      # Amazon Nova multimodal embedding models over Bedrock InvokeModel.
      class NovaEmbeddings < InvokeModel
        DEFAULT_EMBEDDING_PURPOSE = "GENERIC_INDEX"
        INPUT_TOKENS_HEADER       = "x-amzn-bedrock-input-token-count"
        MEDIA_TYPES               = %w[image audio video]

        def rejected_options(operation : String) : Array(String)
          operation == "embed" ? %w[title] : super
        end

        def embed(text : EmbeddingInput, *, model : String?, dimensions : Int32?, task_type : String? = nil,
                  title : String? = nil, with sources = nil, provider_options : Payload = Payload.new) : Embedding
          attachment = embedding_attachment(text, embedding_attachments(text, sources))
          track_usage("embedding") do
            responses = embedding_texts(text).map do |value|
              payload = render_embedding_payload(value, model: model, dimensions: dimensions, task_type: task_type,
                with: attachment ? [attachment] : [] of Attachment, provider_options: provider_options)
              signed_post(embedding_url(model: model), payload).tap { |response| record_embedding_attempt(response) }
            end

            parse_single_embedding_responses(responses, model: model, text: text)
          end
        end

        # *with* holds the one attachment to embed, if any.
        def render_embedding_payload(text : EmbeddingInput, *, model : String?, dimensions : Int32?,
                                     task_type : String? = nil, title : String? = nil,
                                     with attachments : Array(Attachment) = [] of Attachment,
                                     provider_options : Payload = Payload.new) : Payload
          params = json(embeddingPurpose: task_type || DEFAULT_EMBEDDING_PURPOSE)
          attachment = attachments.first?
          params.merge!(attachment ? render_embedding_media(attachment) : render_embedding_text(text))
          params["embeddingDimension"] = JSON::Any.new(dimensions.to_i64) if dimensions

          deep_merge_provider_options(
            json(taskType: "SINGLE_EMBEDDING", singleEmbeddingParams: params),
            provider_options
          )
        end

        private def embedding_attachment(text : EmbeddingInput, attachments : Array(Attachment)) : Attachment?
          attachment = single_embedding_attachment(attachments, "Nova Multimodal Embeddings")
          return unless attachment

          unless text.to_s.empty?
            raise ArgumentError.new("Nova Multimodal Embeddings embeds text or an attachment, not both")
          end
          raise UnsupportedAttachmentError.new(attachment.mime_type) unless MEDIA_TYPES.includes?(attachment.type)

          attachment
        end

        private def render_embedding_text(text : EmbeddingInput) : Payload
          json(text: {truncationMode: "END", value: text.to_s})
        end

        private def render_embedding_media(attachment : Attachment) : Payload
          source = {"bytes" => JSON::Any.new(attachment.encoded)}
          case attachment.type
          when "video"
            format = attachment.extension || attachment.format
            json(video: {format: format, embeddingMode: "AUDIO_VIDEO_COMBINED", source: source})
          else
            {attachment.type => json_value({format: attachment.format, source: source})}
          end
        end

        private def parse_embedding(body : JSON::Any) : Embedding::RawVector
          Embedding.raw_vector(Support::JSONValue.dig?(body, "embeddings", 0, "embedding"))
        end

        # Nova leaves the count out of its body and sends it as a header.
        private def embedding_attempt_tokens(responses : Array(Transport::Response)) : Array(Tokens?)
          responses.map do |response|
            Tokens.new(input: response.headers[INPUT_TOKENS_HEADER]?.try(&.to_i64?)).as(Tokens?)
          end
        end
      end
    end
  end
end
