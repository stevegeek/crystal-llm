# ported from lib/ruby_llm/protocols/chat_completions/media.rb @ ruby_llm 2.2.3
require "json"

module CrystalLLM
  module Protocols
    class ChatCompletions < Protocol
      # Handles formatting of media content (images, audio) for OpenAI APIs.
      #
      # Divergences from ruby_llm:
      # - The module is both included in the protocol and called directly
      #   (`Media.render_parts(content, attachments) { |attachment| ... }`), as
      #   ruby_llm's `module_function` allows.
      # - A content is a String, an Array of parts, or nil (`Content`), and a
      #   part is a `Hash(String, JSON::Any)` (`Part`).
      # - The attachment strategies ("pdf", "all", "none") and resolutions are
      #   Strings; a Symbol is accepted.
      # - ruby_llm's `with_image_detail` defaults `original_detail:` to
      #   `@provider&.original_image_detail?`, which is the provider's answer
      #   on a protocol and nil on the module. Here the default is
      #   `original_image_detail?`: false on the module, and the provider's
      #   answer on `ChatCompletions`.
      module Media
        extend self

        # What a message's `content` field holds.
        alias Content = String | Array(JSON::Any) | Nil

        # One element of a content array.
        alias Part = Hash(String, JSON::Any)

        def supported_attachment?(attachment : Attachment, *, document_attachments : String | Symbol = "pdf",
                                  image_attachments : Bool = true, audio_attachments : Bool = true) : Bool
          return document_attachments.to_s != "none" if attachment.provider_file?

          case attachment.type
          when "image" then image_attachments
          when "audio" then audio_attachments
          when "text"  then true
          when "pdf", "document"
            document_attachments.to_s == "all" || (document_attachments.to_s == "pdf" && attachment.pdf?)
          else false
          end
        end

        def render_content(content : String?, attachments : Array(Attachment) = [] of Attachment, *,
                           document_attachments : String | Symbol = "pdf", image_attachments : Bool = true,
                           audio_attachments : Bool = true) : Content
          render_parts(content, attachments) do |attachment|
            render_attachment(
              attachment,
              document_attachments: document_attachments,
              image_attachments: image_attachments,
              audio_attachments: audio_attachments
            )
          end
        end

        # Shared preamble and attachment loop for OpenAI-compatible providers.
        # The block formats a single attachment in the provider's dialect.
        def render_parts(content : String?, attachments : Array(Attachment) = [] of Attachment,
                         & : Attachment -> Part) : Content
          return content if attachments.empty?

          parts = [] of JSON::Any
          parts << JSON::Any.new(render_text(content)) if content

          attachments.each do |attachment|
            parts << JSON::Any.new(yield attachment)
          end

          parts
        end

        def render_attachment(attachment : Attachment, *, document_attachments : String | Symbol,
                              image_attachments : Bool, audio_attachments : Bool) : Part
          unless supported_attachment?(attachment, document_attachments: document_attachments,
                   image_attachments: image_attachments, audio_attachments: audio_attachments)
            raise UnsupportedAttachmentError.new(attachment.mime_type)
          end

          if attachment.provider_file?
            return render_provider_file(attachment, document_attachments: document_attachments)
          end

          case attachment.type
          when "image"
            with_image_detail(render_image(attachment), attachment)
          when "audio"
            render_audio(attachment)
          when "pdf", "document"
            render_document_attachment(attachment, document_attachments)
          when "text"
            render_text_file(attachment)
          else
            raise UnsupportedAttachmentError.new(attachment.mime_type)
          end
        end

        def render_image(image : Attachment) : Part
          Support::JSONValue.object(type: "image_url", image_url: {url: image.url_or_data_uri})
        end

        def with_image_detail(part : Part, image : Attachment, *,
                              original_detail : Bool = original_image_detail?) : Part
          resolution = image.resolution
          return part unless resolution

          part["image_url"].as_h["detail"] = JSON::Any.new(image_detail(resolution, original_detail: original_detail))
          part
        end

        def image_detail(resolution : String | Symbol, *, original_detail : Bool = false) : String
          return "low" if resolution.to_s == "low"
          return "original" if resolution.to_s == "original" && original_detail

          "high"
        end

        def render_document(document : Attachment) : Part
          Support::JSONValue.object(type: "file", file: {filename: document.filename, file_data: document.for_llm})
        end

        def render_provider_file(file : Attachment, *, document_attachments : String | Symbol) : Part
          raise UnsupportedAttachmentError.new(file.mime_type) if document_attachments.to_s == "none"

          Support::JSONValue.object(type: "file", file: {file_id: file.provider_file_id})
        end

        def render_text_file(text_file : Attachment) : Part
          Support::JSONValue.object(type: "text", text: text_file.for_llm)
        end

        def render_audio(audio : Attachment) : Part
          Support::JSONValue.object(type: "input_audio", input_audio: {data: audio.encoded, format: audio.format})
        end

        def render_text(text : String) : Part
          Support::JSONValue.object(type: "text", text: text)
        end

        def render_document_attachment(attachment : Attachment, strategy : String | Symbol) : Part
          return render_document(attachment) if strategy.to_s == "all"
          return render_document(attachment) if strategy.to_s == "pdf" && attachment.pdf?

          raise UnsupportedAttachmentError.new(attachment.mime_type)
        end

        # Whether an image sent at its original resolution asks for the
        # "original" detail. `ChatCompletions` asks its provider.
        private def original_image_detail? : Bool
          false
        end
      end
    end
  end
end
