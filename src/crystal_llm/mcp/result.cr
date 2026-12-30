# ported from lib/ruby_llm/mcp/result.rb @ ruby_llm 2.3.0
require "json"
require "./content"

module CrystalLLM
  class MCP
    # The result of calling an MCP tool. Text, files, and structured data
    # each have their own reader.
    #
    #     result = linear.call(:list_issues, query: "bug")
    #     result.text        # => "Found 3 issues..."
    #     result.structured  # => {"issues" => [...]}
    #     result.attachments # => [#<CrystalLLM::Attachment ...>]
    #     result.meta        # => {"com.linear/request_id" => "..."}
    #
    # In a chat, the result of a tool with a UI stays on its tool result
    # message as `Message#mcp_result`, so your app can render the UI again.
    class Result
      include Support::Inspectable

      # The text of the result, with text blocks joined by blank lines.
      getter text : String

      # Images, audio, and embedded files, as Attachment objects.
      getter attachments : Array(Attachment)

      # The structured content, parsed from JSON, or nil.
      getter structured : JSON::Any?

      # The result's `_meta` as the server sent it: a Hash with String keys,
      # empty when there is none.
      getter meta : Hash(String, JSON::Any)

      # The URI of the UI that renders the result, from its tool's
      # `MCP::Tool#ui_uri`, or nil for a tool without one.
      getter ui_uri : String?

      # :nodoc:
      def self.load(data : Hash(String, JSON::Any)) : Result
        new(Support::JSONValue.hash?(data["result"]?) || {} of String => JSON::Any,
          Support::JSONValue.string?(data["ui_uri"]?))
      end

      # :nodoc:
      def initialize(@data : Hash(String, JSON::Any), @ui_uri : String? = nil)
        @structured = Support::JSONValue.presence(@data["structuredContent"]?)
        @meta = Support::JSONValue.hash?(@data["_meta"]?) || {} of String => JSON::Any
        @text, @attachments = Content.read(@data["content"]?)
      end

      # :nodoc:
      def self.new(data : JSON::Any?, ui_uri : String? = nil) : Result
        new(data.try(&.as_h?) || {} of String => JSON::Any, ui_uri)
      end

      # Returns whether the tool reported a failure.
      def error? : Bool
        @data["isError"]?.try(&.raw) == true
      end

      # Returns what a chat sends to the model: the text, or the structured
      # content as JSON when there is no text, followed by any attachments.
      def content : String | Array(Attachment | JSON::Any)
        structured = @structured
        body = text.empty? && structured ? structured.to_json : text
        return body if attachments.empty?

        parts = [JSON::Any.new(body)] of Attachment | JSON::Any
        attachments.each { |attachment| parts << attachment }
        parts
      end

      # Returns the result as the server sent it.
      def to_h : Hash(String, JSON::Any)
        @data
      end

      # :nodoc:
      def dump : Hash(String, JSON::Any)
        {"ui_uri" => JSON::Any.new(ui_uri), "result" => JSON::Any.new(to_h)}
      end

      private def inspect_attributes
        {text: text, structured: structured, attachments: attachments.empty? ? nil : attachments.size,
         error: error? || nil, ui_uri: ui_uri}
      end
    end
  end
end
