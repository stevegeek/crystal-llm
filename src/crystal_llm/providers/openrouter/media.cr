# ported from lib/ruby_llm/providers/openrouter/media.rb @ ruby_llm 2.2.3
require "json"

module CrystalLLM
  module Providers
    class OpenRouter < Provider
      # Handles media content for OpenRouter, which adds video input parts
      # to the standard Chat Completions vocabulary.
      module Media
        extend self

        def supported_attachment?(attachment : Attachment) : Bool
          attachment.video? || Protocols::ChatCompletions::Media.supported_attachment?(attachment)
        end

        def render_content(content : String?,
                           attachments : Array(Attachment) = [] of Attachment) : Protocols::ChatCompletions::Media::Content
          Protocols::ChatCompletions::Media.render_parts(content, attachments) do |attachment|
            if attachment.type == "video"
              render_video(attachment)
            else
              Protocols::ChatCompletions::Media.render_attachment(
                attachment, document_attachments: :pdf, image_attachments: true, audio_attachments: true
              )
            end
          end
        end

        def render_video(video : Attachment) : Protocols::ChatCompletions::Media::Part
          Support::JSONValue.object(type: "video_url", video_url: {url: video.url_or_data_uri})
        end
      end
    end
  end
end
