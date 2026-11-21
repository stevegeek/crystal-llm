# ported from lib/ruby_llm/providers/openrouter/embeddings.rb @ ruby_llm 2.2.3
require "json"

module CrystalLLM
  module Providers
    class OpenRouter < Provider
      # Text and multimodal embedding requests for OpenRouter.
      module Embeddings
        EMBEDDING_MEDIA_TYPES = {"audio" => "input_audio", "video" => "input_video", "pdf" => "input_file"}

        def rejected_options(operation : String) : Array(String)
          operation == "embed" ? %w[title] : super
        end

        def embedding_media? : Bool
          true
        end

        def render_embedding_payload(text : Protocol::EmbeddingInput, *, model : String?, dimensions : Int32?,
                                     task_type : String? = nil, title : String? = nil,
                                     with attachments : Array(Attachment) = [] of Attachment,
                                     provider_options : Protocol::Payload = Protocol::Payload.new) : Protocol::Payload
          input = if attachments.empty?
                    json_value(text)
                  else
                    if text.is_a?(Array)
                      raise ArgumentError.new("embed one text at a time when embedding attachments")
                    end

                    json_value([{content: render_embedding_content(text, attachments)}])
                  end

          # ruby_llm calls the Chat Completions renderer with this input; it
          # takes texts only here, so its three fields are written out.
          payload = compact(json(model: model, input: input, dimensions: dimensions))
          payload["input_type"] = JSON::Any.new(task_type) if task_type
          payload.merge(provider_options)
        end

        private def render_embedding_content(
          text : String?, attachments : Array(Attachment),
        ) : Protocols::ChatCompletions::Media::Content
          Protocols::ChatCompletions::Media.render_parts(text, attachments) do |attachment|
            render_embedding_attachment(attachment)
          end
        end

        private def render_embedding_attachment(attachment : Attachment) : Protocols::ChatCompletions::Media::Part
          raise UnsupportedAttachmentError.new(attachment.mime_type) if attachment.provider_file?

          if type = EMBEDDING_MEDIA_TYPES[attachment.type]?
            {
              "type" => JSON::Any.new(type),
              type   => json_value({data: attachment.for_llm, format: attachment.format}),
            }
          elsif attachment.type == "image"
            Protocols::ChatCompletions::Media.render_image(attachment)
          else
            Protocols::ChatCompletions::Media.render_attachment(
              attachment, document_attachments: :none, image_attachments: true, audio_attachments: false
            )
          end
        end
      end
    end
  end
end
