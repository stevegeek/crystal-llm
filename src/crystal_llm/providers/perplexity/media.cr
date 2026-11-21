# ported from lib/ruby_llm/providers/perplexity/media.rb @ ruby_llm 2.2.3
require "json"

module CrystalLLM
  module Providers
    class Perplexity < Provider
      # Handles Perplexity Sonar media content.
      #
      # Called on the module, as ruby_llm's `module_function` allows; the
      # protocol's `Chat` delegates to it.
      module Media
        extend self

        def supported_attachment?(attachment : Attachment) : Bool
          %w[image pdf document text].includes?(attachment.type)
        end

        def render_content(content : String?,
                           attachments : Array(Attachment) = [] of Attachment) : Protocols::ChatCompletions::Media::Content
          Protocols::ChatCompletions::Media.render_parts(content, attachments) do |attachment|
            raise UnsupportedAttachmentError.new(attachment.mime_type) unless supported_attachment?(attachment)

            case attachment.type
            when "image"
              Protocols::ChatCompletions::Media.render_image(attachment)
            when "pdf", "document"
              render_document(attachment)
            else
              Protocols::ChatCompletions::Media.render_text_file(attachment)
            end
          end
        end

        def render_document(attachment : Attachment) : Protocols::ChatCompletions::Media::Part
          Support::JSONValue.object(type: "file_url",
            file_url: {url: attachment.url? ? attachment.source.to_s : attachment.encoded})
        end
      end
    end
  end
end
