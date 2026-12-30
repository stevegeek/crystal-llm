# ported from lib/ruby_llm/providers/mistral/media.rb @ ruby_llm 2.3.0
require "json"

module CrystalLLM
  module Providers
    class Mistral < Provider
      # Handles media content for Mistral Chat Completions.
      module Media
        extend self

        def supported_attachment?(attachment : Attachment) : Bool
          %w[image audio pdf document text].includes?(attachment.type)
        end

        def render_content(content : String?,
                           attachments : Array(Attachment) = [] of Attachment) : Protocols::ChatCompletions::Media::Content
          Protocols::ChatCompletions::Media.render_parts(content, attachments) do |attachment|
            raise UnsupportedAttachmentError.new(attachment.mime_type) unless supported_attachment?(attachment)

            case attachment.type
            when "image"
              render_image(attachment)
            when "audio"
              Protocols::ChatCompletions::Media.render_audio(attachment)
            when "pdf", "document"
              render_document(attachment)
            else
              Protocols::ChatCompletions::Media.render_text_file(attachment)
            end
          end
        end

        def render_image(image : Attachment) : Protocols::ChatCompletions::Media::Part
          Support::JSONValue.object(type: "image_url", image_url: image.url_or_data_uri)
        end

        def render_document(document : Attachment) : Protocols::ChatCompletions::Media::Part
          Support::JSONValue.object(type: "document_url", document_url: document.url_or_data_uri)
        end
      end
    end
  end
end
