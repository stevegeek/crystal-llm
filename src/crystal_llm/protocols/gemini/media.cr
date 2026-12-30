# ported from lib/ruby_llm/protocols/gemini/media.rb @ ruby_llm 2.3.0
require "base64"
require "json"

module CrystalLLM
  module Protocols
    class Gemini < Protocol
      # Media handling methods for the Gemini API integration.
      #
      # Divergences from ruby_llm:
      # - The module is both included in the protocol and called directly
      #   (`Media.render_content(text, attachments)`), as ruby_llm's
      #   `module_function` allows.
      # - Inline data is decoded as leniently as Ruby's `Base64.decode64`
      #   (`decode64`), since `Base64.decode` raises on what Ruby skips.
      # - A part is a `Hash(String, JSON::Any)` (`Part`). ruby_llm tells the
      #   parts it rendered (Symbol keys) from the parts a model sent (String
      #   keys); here both have String keys, and the code that needs to know
      #   decides before it renders.
      module Media
        extend self

        # One element of a `parts` array.
        alias Part = Hash(String, JSON::Any)

        SUPPORTED_TYPES  = %w[image audio video pdf text]
        RESOLUTION_TYPES = %w[image video pdf]
        EXCEL_MIME_TYPES = %w[
          application/vnd.ms-excel
          application/vnd.openxmlformats-officedocument.spreadsheetml.sheet
        ]

        def supported_attachment?(attachment : Attachment) : Bool
          SUPPORTED_TYPES.includes?(attachment.type) || EXCEL_MIME_TYPES.includes?(attachment.mime_type)
        end

        def render_content(content : String?, attachments : Array(Attachment) = [] of Attachment) : Array(Part)
          parts = [] of Part
          parts << render_text(content) if content

          attachments.each do |attachment|
            part = with_media_resolution(render_content_attachment(attachment), attachment)
            parts << with_media_processing(part, attachment)
          end

          parts
        end

        def render_content_attachment(attachment : Attachment) : Part
          raise UnsupportedAttachmentError.new(attachment.mime_type) unless supported_attachment?(attachment)

          return render_file_data(attachment) if attachment.provider_file?

          attachment.type == "text" ? render_text_file(attachment) : render_attachment(attachment)
        end

        def render_attachment(attachment : Attachment) : Part
          Support::JSONValue.object(inline_data: {mime_type: attachment.mime_type, data: attachment.encoded})
        end

        def with_media_resolution(part : Part, attachment : Attachment) : Part
          resolution = attachment.resolution
          return part unless resolution && RESOLUTION_TYPES.includes?(attachment.type)

          level = resolution == "original" ? "ultra_high" : resolution
          level = "high" if level == "ultra_high" && attachment.type != "image"
          part.merge(Support::JSONValue.object(media_resolution: {level: "MEDIA_RESOLUTION_#{level.upcase}"}))
        end

        def with_media_processing(part : Part, attachment : Attachment) : Part
          processing = attachment.processing
          return part unless processing && attachment.video?

          part.merge({"media_processing" => JSON::Any.new(processing.upcase)})
        end

        def render_file_data(attachment : Attachment) : Part
          uri = attachment.provider_file_uri || attachment.provider_file_id
          Support::JSONValue.object(file_data: {mime_type: attachment.mime_type, file_uri: uri})
        end

        def render_text_file(text_file : Attachment) : Part
          {"text" => JSON::Any.new(text_file.for_llm)}
        end

        def render_text(text : String) : Part
          {"text" => JSON::Any.new(text)}
        end

        def attachment_filename(mime_type : String?, index : Int32) : String
          return "gemini_attachment_#{index + 1}" unless mime_type

          extension = mime_type.split('/').last? || ""
          extension = "jpg" if extension == "jpeg"
          extension = "txt" if extension == "plain"
          extension = "mp3" if mime_type == "audio/mpeg"
          extension = extension.tr("+", ".")
          "gemini_attachment_#{index + 1}.#{extension}"
        end
      end

      # Reads the text and the files out of the parts of an answer.
      private def build_response_content(parts : Array(JSON::Any)) : {String?, Array(Attachment)}
        text = [] of String
        attachments = [] of Attachment

        parts.each_with_index do |part, index|
          if value = truthy_value(dig(part, "text"))
            text << (value.as_s? || value.to_json)
          elsif inline_data = truthy_value(dig(part, "inlineData"))
            build_inline_attachment(inline_data, index).try { |attachment| attachments << attachment }
          elsif file_data = truthy_value(dig(part, "fileData"))
            build_file_attachment(file_data, index).try { |attachment| attachments << attachment }
          end
        end

        joined = text.join
        {joined.empty? ? nil : joined, attachments}
      end

      private def build_inline_attachment(inline_data : JSON::Any, index : Int32) : Attachment?
        encoded = Support::JSONValue.string?(Support::JSONValue.dig?(inline_data, "data"))
        return unless encoded

        mime_type = Support::JSONValue.string?(Support::JSONValue.dig?(inline_data, "mimeType"))
        io = IO::Memory.new(decode64(encoded))

        filename = Media.attachment_filename(mime_type, index)
        Attachment.new(io, filename: filename)
      rescue error : ArgumentError
        CrystalLLM.logger.warn { "Failed to decode Gemini inline data attachment: #{error.message}" }
        nil
      end

      # Ruby's lenient `Base64.decode64`: characters outside the alphabet are
      # skipped, decoding stops at the first `=`, and a lone trailing
      # character is dropped. `Base64.decode` would raise instead.
      private def decode64(encoded : String) : Bytes
        text = encoded[0, encoded.index('=') || encoded.size]
        text = text.delete { |char| !(char.ascii_alphanumeric? || char.in?('+', '/')) }
        text = text[0, text.size - 1] if text.size % 4 == 1
        Base64.decode(text + "=" * ((4 - text.size % 4) % 4))
      end

      private def build_file_attachment(file_data : JSON::Any, index : Int32) : Attachment?
        uri = Support::JSONValue.string?(Support::JSONValue.dig?(file_data, "fileUri"))
        return unless uri

        mime_type = Support::JSONValue.string?(Support::JSONValue.dig?(file_data, "mimeType"))
        filename = Support::JSONValue.string?(Support::JSONValue.dig?(file_data, "filename")) ||
                   Media.attachment_filename(mime_type, index)
        Attachment.new(uri, filename: filename, mime_type: mime_type, config: @config)
      end

      # Ruby's `value || other`: nil for a missing key, JSON null, and false.
      private def truthy_value(value : JSON::Any?) : JSON::Any?
        value if value && Support::JSONValue.truthy?(value)
      end

      # The elements of a JSON array, or none for anything else.
      private def json_list(value : JSON::Any?) : Array(JSON::Any)
        value.try(&.as_a?) || [] of JSON::Any
      end

      private def dig(value : JSON::Any | Hash(String, JSON::Any) | Nil, *path : String | Int) : JSON::Any?
        Support::JSONValue.dig?(value, *path)
      end
    end
  end
end
