# ported from lib/ruby_llm/protocols/anthropic/media.rb @ ruby_llm 2.3.0
require "json"

module CrystalLLM
  module Protocols
    class Anthropic < Protocol
      # Handles formatting of media content (images, PDFs, audio) for Anthropic.
      #
      # Divergences from ruby_llm:
      # - The module is both included in the protocol and called directly
      #   (`Media.render_content(content, attachments)`), as ruby_llm's
      #   `module_function` allows.
      # - A content block is a `Hash(String, JSON::Any)` (`Block`), and the
      #   blocks of a message an `Array(JSON::Any)`.
      module Media
        extend self

        # One content block.
        alias Block = Hash(String, JSON::Any)

        def supported_attachment?(attachment : Attachment) : Bool
          attachment.provider_file? || %w[image pdf text].includes?(attachment.type)
        end

        def render_content(content : String?, attachments : Array(Attachment) = [] of Attachment, *,
                           citations : Bool = false) : Array(JSON::Any)
          parts = [] of JSON::Any
          parts << JSON::Any.new(render_text(content)) unless content.nil? || content.empty?

          attachments.each do |attachment|
            raise UnsupportedAttachmentError.new(attachment.mime_type) unless supported_attachment?(attachment)

            if attachment.provider_file?
              parts << JSON::Any.new(render_provider_file(attachment, citations: citations))
              next
            end

            case attachment.type
            when "image"
              parts << JSON::Any.new(render_image(attachment))
            when "pdf"
              parts << JSON::Any.new(render_pdf(attachment, citations: citations))
            when "text"
              parts << JSON::Any.new(citations ? render_text_document(attachment) : render_text_file(attachment))
            end
          end

          parts
        end

        def render_text(text : String) : Block
          Support::JSONValue.object(type: "text", text: text)
        end

        def render_image(image : Attachment) : Block
          if image.url?
            Support::JSONValue.object(type: "image", source: {type: "url", url: image.source.to_s})
          else
            Support::JSONValue.object(
              type: "image",
              source: {type: "base64", media_type: image.mime_type, data: image.encoded}
            )
          end
        end

        def render_provider_file(file : Attachment, *, citations : Bool = false) : Block
          return render_provider_image(file) if file.image?

          document = Support::JSONValue.object(type: "document", source: {type: "file", file_id: file.provider_file_id})
          enable_citations(document, file) if citations
          document
        end

        def render_provider_image(image : Attachment) : Block
          Support::JSONValue.object(type: "image", source: {type: "file", file_id: image.provider_file_id})
        end

        def render_pdf(pdf : Attachment, *, citations : Bool = false) : Block
          document = Support::JSONValue.object(type: "document", source: pdf_source(pdf))

          enable_citations(document, pdf) if citations
          document
        end

        def pdf_source(pdf : Attachment) : Block
          if pdf.url?
            Support::JSONValue.object(type: "url", url: pdf.source.to_s)
          else
            Support::JSONValue.object(type: "base64", media_type: pdf.mime_type, data: pdf.encoded)
          end
        end

        def render_text_file(text_file : Attachment) : Block
          Support::JSONValue.object(type: "text", text: text_file.for_llm)
        end

        # Text attachments become citable documents when citations are enabled.
        def render_text_document(text_file : Attachment) : Block
          document = Support::JSONValue.object(
            type: "document",
            source: {type: "text", media_type: "text/plain", data: text_file.content}
          )

          enable_citations(document, text_file)
          document
        end

        def enable_citations(document : Block, attachment : Attachment) : Nil
          attachment.filename.try { |filename| document["title"] = JSON::Any.new(filename) }
          document["citations"] = Support::JSONValue.any({enabled: true})
        end
      end
    end
  end
end
