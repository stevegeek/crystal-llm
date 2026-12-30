# ported from lib/ruby_llm/protocols/cohere/media.rb @ ruby_llm 2.3.0
require "json"

module CrystalLLM
  module Protocols
    class Cohere < Protocol
      # Handles formatting of media content for the Cohere v2 API.
      #
      # Divergence from ruby_llm: the module is both included in the protocol
      # and called directly (`Media.render_content(content, attachments)`), as
      # ruby_llm's `module_function` allows. A content block is a
      # `Hash(String, JSON::Any)` (`Part`).
      module Media
        extend self

        # One content block.
        alias Part = Hash(String, JSON::Any)

        # Cohere resolves a remote image by its extension and rejects a URL
        # without one, so those are inlined from the bytes already fetched.
        URL_IMAGE_EXTENSIONS = %w[png jpeg jpg gif webp]

        def supported_attachment?(attachment : Attachment) : Bool
          %w[image text].includes?(attachment.type)
        end

        # Cohere user messages accept only text and image_url blocks. Text
        # attachments become citable documents when citations are on, so they
        # are pulled out of the message and left out of the content blocks.
        def render_content(content : String?, attachments : Array(Attachment) = [] of Attachment, *,
                           citations : Bool = false) : Array(JSON::Any)
          parts = [] of JSON::Any
          parts << JSON::Any.new(render_text(content)) if content

          attachments.each do |attachment|
            raise UnsupportedAttachmentError.new(attachment.mime_type) unless supported_attachment?(attachment)

            case attachment.type
            when "image"
              parts << JSON::Any.new(render_image(attachment))
            when "text"
              parts << JSON::Any.new(render_text(attachment.for_llm)) unless citations
            end
          end

          parts
        end

        def render_text(text : String) : Part
          Support::JSONValue.object(type: "text", text: text)
        end

        def render_image(image : Attachment) : Part
          Support::JSONValue.object(type: "image_url", image_url: {url: image_source(image)})
        end

        def image_source(image : Attachment) : String
          return image.source.to_s if image.url? && URL_IMAGE_EXTENSIONS.includes?(image.extension)

          "data:#{image.mime_type};base64,#{image.encoded}"
        end

        # Text attachments across the conversation become the request's
        # top-level documents array, which is what Cohere cites against.
        def render_documents(messages : Array(Message)) : Array(JSON::Any)
          index = -1

          messages.flat_map do |message|
            message.attachments.select(&.text?).map do |attachment|
              index += 1
              Support::JSONValue.any({
                id:   "doc:#{index}",
                data: Support::JSONValue.compact(
                  Support::JSONValue.object(title: attachment.filename, text: attachment.content)),
              })
            end
          end
        end

        def documents?(messages : Array(Message)) : Bool
          messages.any? { |message| message.attachments.any?(&.text?) }
        end
      end
    end
  end
end
