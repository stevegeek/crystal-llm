# ported from lib/ruby_llm/providers/ollama/embeddings.rb @ ruby_llm 2.3.0
require "json"

module CrystalLLM
  module Providers
    class Ollama < Provider
      # Ollama embeds text, an image, and audio together when the input is
      # one object holding each as a field.
      module Embeddings
        EMBEDDING_MEDIA_FIELDS = %w[image audio]

        def embedding_media? : Bool
          true
        end

        # ruby_llm hands the input object to `super` as the text. The text of
        # the base seam is typed here, so the base renders the rest and the
        # object is put in afterwards.
        def render_embedding_payload(text : Protocol::EmbeddingInput, *, model : String?, dimensions : Int32?,
                                     task_type : String? = nil, title : String? = nil,
                                     with attachments : Array(Attachment) = [] of Attachment,
                                     provider_options : Protocol::Payload = Protocol::Payload.new) : Protocol::Payload
          return super if attachments.empty?

          input = media_embedding_input(text, attachments)
          payload = super(nil, model: model, dimensions: dimensions, task_type: task_type, title: title,
            provider_options: Protocol::Payload.new)
          payload["input"] = JSON::Any.new(input)
          payload.merge(provider_options)
        end

        private def media_embedding_input(text : Protocol::EmbeddingInput,
                                          attachments : Array(Attachment)) : Protocol::Payload
          raise ArgumentError.new("embed one text at a time when embedding attachments") if text.is_a?(Array)

          input = Protocol::Payload.new
          input["text"] = JSON::Any.new(text) unless text.to_s.empty?
          attachments.each do |attachment|
            type = attachment.type
            raise UnsupportedAttachmentError.new(attachment.mime_type) unless EMBEDDING_MEDIA_FIELDS.includes?(type)
            raise ArgumentError.new("Ollama embeds one #{type} per input") if input.has_key?(type)

            input[type] = JSON::Any.new(attachment.encoded)
          end
          input
        end
      end
    end
  end
end
