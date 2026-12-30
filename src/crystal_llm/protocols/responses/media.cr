# ported from lib/ruby_llm/protocols/responses/media.rb @ ruby_llm 2.3.0
require "json"

module CrystalLLM
  module Protocols
    class Responses < ChatCompletions
      # Handles formatting of media content for the OpenAI Responses API.
      module Media
        SUPPORTED_TYPES = %w[image pdf document text]

        def supported_attachment?(attachment : Attachment) : Bool
          attachment.provider_file? || SUPPORTED_TYPES.includes?(attachment.type)
        end

        # The content of an input item: the text alone when there are no
        # attachments, or an array of parts.
        def render_content(content : String?,
                           attachments : Array(Attachment) = [] of Attachment) : ChatCompletions::Media::Content
          return content if attachments.empty?

          parts = [] of JSON::Any
          parts << json_value({type: "input_text", text: content}) if content
          attachments.each { |attachment| parts << JSON::Any.new(render_attachment(attachment)) }
          parts
        end

        def render_attachment(attachment : Attachment) : ChatCompletions::Media::Part
          raise UnsupportedAttachmentError.new(attachment.mime_type) unless supported_attachment?(attachment)

          return render_provider_file(attachment) if attachment.provider_file?

          case attachment.type
          when "image"
            render_image(attachment)
          when "pdf", "document"
            render_document(attachment)
          else
            json(type: "input_text", text: attachment.for_llm)
          end
        end

        def render_image(image : Attachment, *, image_url : String = image.url_or_data_uri,
                         original_detail : Bool = @provider.original_image_detail?) : ChatCompletions::Media::Part
          Media.render_image(image, image_url: image_url, original_detail: original_detail)
        end

        # The form `Protocols::OpenAI::Decisions` calls, which is no Responses
        # protocol and says itself whether its provider reads the original
        # detail level.
        def self.render_image(image : Attachment, *, image_url : String = image.url_or_data_uri,
                              original_detail : Bool = false) : ChatCompletions::Media::Part
          part = Support::JSONValue.object(type: "input_image", image_url: image_url)
          if resolution = image.resolution
            part["detail"] = JSON::Any.new(
              ChatCompletions::Media.image_detail(resolution, original_detail: original_detail))
          end
          part
        end

        # The Responses API extracts text from documents, presentations, and
        # spreadsheets as well as PDFs, so every document attachment rides
        # along as a native input_file.
        def render_document(document : Attachment) : ChatCompletions::Media::Part
          return json(type: "input_file", file_url: document.source.to_s) if document.url? && document_urls?

          json(
            type: "input_file",
            filename: document.filename,
            file_data: document.for_llm
          )
        end

        # The provider fetches the URL itself. Dialects opt in once a live
        # request shows their endpoint downloads input_file URLs.
        def document_urls? : Bool
          false
        end

        def render_provider_file(file : Attachment) : ChatCompletions::Media::Part
          json(
            type: "input_file",
            file_id: file.provider_file_id
          )
        end
      end
    end
  end
end
