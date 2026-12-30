# ported from lib/ruby_llm/mcp/resource.rb @ ruby_llm 2.3.0
require "base64"
require "json"
require "../files/saving"
require "./content"

module CrystalLLM
  class MCP
    # A resource on an MCP server: a file, a record, or any data the server
    # names with a URI. Pass one to a chat like any attachment, or save it.
    #
    #     readme = files.resource("file:///project/README.md")
    #     readme.content # => "# My Project..."
    #     readme.save("README.md")
    #     chat.ask "Summarize this", with: readme
    #
    # Resources from `MCP#resources` are read from the server the first time
    # their content is needed.
    #
    # Divergence: `content` is a String for binary resources too, holding the
    # bytes as they are (see "Bytes travel as a String" in PORTING.md).
    class Resource
      include Support::Inspectable
      include Files::Saving

      # The URI that identifies the resource on its server.
      getter uri : String?

      # The resource's name.
      getter name : String?

      # A human-readable title, or nil.
      getter title : String?

      # What the resource is, or nil.
      getter description : String?

      # The MIME type the server reports, or nil.
      getter mime_type : String?

      # The `_meta` the server sent with the resource, as a Hash with String
      # keys, empty when there is none. A resource read with `MCP#resource`
      # has the `_meta` of its contents; one from `MCP#resources` has the
      # `_meta` of the listing.
      getter meta : Hash(String, JSON::Any)

      @content : String? = nil

      # :nodoc:
      def initialize(@mcp : MCP, @data : Hash(String, JSON::Any))
        @uri = Support::JSONValue.string?(@data["uri"]?)
        @name = Support::JSONValue.string?(@data["name"]?) || Content.filename(@uri)
        @title = Support::JSONValue.string?(@data["title"]?)
        @description = Support::JSONValue.string?(@data["description"]?)
        @mime_type = Support::JSONValue.string?(@data["mimeType"]?)
        @meta = Support::JSONValue.hash?(@data["_meta"]?) || {} of String => JSON::Any
      end

      # Returns the resource's content: text for text resources, bytes for
      # binary ones.
      def content : String
        @content ||= if @data.has_key?("text")
                       @data["text"].as_s? || @data["text"].to_s
                     elsif @data.has_key?("blob")
                       String.new(Content.decode(@data["blob"].as_s? || ""))
                     else
                       @mcp.resource(uri.to_s).content
                     end
      end

      # Returns the content as bytes.
      def to_blob : Bytes
        content.to_slice
      end

      # Returns the resource as an Attachment, which is how chats take it
      # through `with:`. The attachment has the MIME type the server reports
      # when the URI has no file extension.
      def to_attachment : Attachment
        filename = Content.filename(uri)
        Content.file(to_blob, mime_type, filename.empty? ? name : filename)
      end

      private def inspect_attributes
        {uri: uri, name: name, mime_type: mime_type}
      end
    end
  end
end
