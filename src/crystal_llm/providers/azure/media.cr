# ported from lib/ruby_llm/providers/azure/media.rb @ ruby_llm 2.2.3
require "json"

module CrystalLLM
  module Providers
    class Azure < Provider
      # Handles formatting of media content (images, audio) for Azure OpenAI-compatible APIs.
      module Media
        extend self

        def supported_attachment?(attachment : Attachment) : Bool
          %w[image audio text].includes?(attachment.type)
        end

        def render_content(content : String?,
                           attachments : Array(Attachment) = [] of Attachment) : Protocols::ChatCompletions::Media::Content
          Protocols::ChatCompletions::Media.render_parts(content, attachments) do |attachment|
            raise UnsupportedAttachmentError.new(attachment.mime_type) unless supported_attachment?(attachment)

            case attachment.type
            when "image"
              Protocols::ChatCompletions::Media.with_image_detail(render_image(attachment), attachment,
                original_detail: true)
            when "audio"
              Protocols::ChatCompletions::Media.render_audio(attachment)
            else
              Protocols::ChatCompletions::Media.render_text_file(attachment)
            end
          end
        end

        def render_image(image : Attachment) : Protocols::ChatCompletions::Media::Part
          Support::JSONValue.object(type: "image_url", image_url: {url: image.for_llm})
        end
      end
    end
  end
end
