# ported from lib/ruby_llm/mcp/content.rb @ ruby_llm 2.3.0
require "base64"
require "json"
require "mime"
require "uri"

module CrystalLLM
  class MCP
    # Reads MCP content blocks into text and attachments. Tool results and
    # prompt messages share the format.
    #
    # Divergence: the extension a file is named with comes from Crystal's
    # `MIME` database, where ruby_llm asks marcel. That database reads the
    # system's, which lists a type's extensions in no reliable order, so the
    # common types take the extension marcel gives them first.
    #
    # :nodoc:
    module Content
      alias Part = String | Attachment

      # The first extension marcel lists for common types.
      private EXTENSIONS = {
        "text/plain" => "txt", "text/markdown" => "md", "text/csv" => "csv", "text/html" => "html",
        "application/json" => "json", "application/pdf" => "pdf", "image/png" => "png", "image/jpeg" => "jpg",
      }

      def self.read(blocks : JSON::Any?) : {String, Array(Attachment)}
        texts = [] of String
        attachments = [] of Attachment
        list = blocks.try(&.as_a?) || (blocks.nil? || blocks.raw.nil? ? [] of JSON::Any : [blocks])
        list.each do |block|
          case part = part(block)
          when String     then texts << part
          when Attachment then attachments << part
          end
        end
        {texts.join("\n\n"), attachments}
      end

      def self.read(blocks : Array(JSON::Any)) : {String, Array(Attachment)}
        read(JSON::Any.new(blocks))
      end

      def self.part(block : JSON::Any) : Part?
        data = block.as_h? || return
        case Support::JSONValue.string?(data["type"]?)
        when "text"
          Support::JSONValue.string?(data["text"]?)
        when "image", "audio"
          attachment(data["data"]?, Support::JSONValue.string?(data["mimeType"]?), data["type"].as_s)
        when "resource"
          embedded(Support::JSONValue.hash?(data["resource"]?) || {} of String => JSON::Any)
        when "resource_link"
          title = Support::JSONValue.string?(data["title"]?) || Support::JSONValue.string?(data["name"]?)
          [title, Support::JSONValue.string?(data["uri"]?)].compact.join(": ")
        end
      end

      def self.embedded(resource : Hash(String, JSON::Any)) : Part?
        if text = Support::JSONValue.string?(resource["text"]?)
          return text
        end
        blob = resource["blob"]?
        return if blob.nil? || blob.raw.nil? || blob.raw == false

        attachment(blob, Support::JSONValue.string?(resource["mimeType"]?),
          filename(Support::JSONValue.string?(resource["uri"]?)))
      end

      def self.attachment(data : JSON::Any?, mime_type : String?, name : String?) : Attachment
        file(decode(data.try { |value| value.as_s? || value.to_s } || ""), mime_type, name)
      end

      # Ruby's `Base64.decode64` skips what is not Base64.
      def self.decode(text : String) : Bytes
        cleaned = text.gsub(/[^A-Za-z0-9+\/=_-]/, "")
        Base64.decode(cleaned)
      rescue Base64::Error
        Bytes.empty
      end

      def self.file(bytes : Bytes | String, mime_type : String?, name : String?) : Attachment
        name = name.nil? || name.empty? ? "resource" : name
        extension = mime_type.try { |type| extension_for(type) }
        name = "#{name}.#{extension}" unless name.includes?('.') || extension.nil?
        io = IO::Memory.new
        io.write(bytes.is_a?(String) ? bytes.to_slice : bytes)
        io.rewind
        Attachment.new(io, filename: name)
      end

      def self.filename(uri : String?) : String
        File.basename(URI.parse(uri.to_s).path.to_s)
      rescue URI::Error
        "resource"
      end

      private def self.extension_for(mime_type : String) : String?
        EXTENSIONS[mime_type]? || MIME.extensions(mime_type).first?.try(&.lchop('.'))
      rescue ArgumentError
        nil
      end
    end
  end
end
