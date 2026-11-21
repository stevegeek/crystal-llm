# ported from lib/ruby_llm/mcp/apps.rb @ ruby_llm 2.2.3
require "json"

module CrystalLLM
  class MCP
    # Reads what the MCP Apps extension keeps in a tool's _meta: the UI that
    # renders the tool's results, and who may call the tool. Servers on older
    # SDKs name the UI with the flat ui/resourceUri key the spec deprecated.
    #
    # :nodoc:
    module Apps
      EXTENSION  = "io.modelcontextprotocol/ui"
      MIME_TYPE  = "text/html;profile=mcp-app"
      VISIBILITY = %w[model app]

      def self.uri(meta : Hash(String, JSON::Any)) : String?
        Support::JSONValue.string?(Support::JSONValue.dig?(meta, "ui", "resourceUri")) ||
          Support::JSONValue.string?(meta["ui/resourceUri"]?)
      end

      def self.visibility(meta : Hash(String, JSON::Any)) : Array(String)
        declared = Support::JSONValue.dig?(meta, "ui", "visibility")
        return VISIBILITY.dup if declared.nil? || declared.raw.nil?

        declared.as_a?.try(&.map { |kind| kind.as_s? || kind.to_json }) || [declared.as_s? || declared.to_json]
      end
    end
  end
end
