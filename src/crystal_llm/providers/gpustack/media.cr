# ported from lib/ruby_llm/providers/gpustack/media.rb @ ruby_llm 2.2.3
require "json"

module CrystalLLM
  module Providers
    class GPUStack < Provider
      # Formats media content for GPUStack chat completions.
      #
      # Like `Protocols::ChatCompletions::Media`, the module is both included
      # in the protocol and called directly.
      module Media
        extend self

        def supported_attachment?(attachment : Attachment) : Bool
          %w[image audio video text].includes?(attachment.type)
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
            when "video"
              render_video(attachment)
            else
              Protocols::ChatCompletions::Media.render_text_file(attachment)
            end
          end
        end

        def render_image(image : Attachment) : Protocols::ChatCompletions::Media::Part
          Support::JSONValue.object(type: "image_url", image_url: {url: image.for_llm, detail: "auto"})
        end

        def render_video(video : Attachment) : Protocols::ChatCompletions::Media::Part
          Support::JSONValue.object(type: "video_url", video_url: {url: video.for_llm})
        end
      end
    end
  end
end
