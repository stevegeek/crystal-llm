# ported from lib/ruby_llm/mcp/error.rb @ ruby_llm 2.2.3
require "json"
require "../error"

module CrystalLLM
  class MCP
    # Raised when an MCP server answers with a JSON-RPC error, an unexpected
    # HTTP status, or not at all.
    #
    #     begin
    #       github.call(:search_issues, query: "flaky")
    #     rescue error : CrystalLLM::MCP::Error
    #       error.code # => -32602
    #     end
    class Error < CrystalLLM::Error
      # The JSON-RPC error code, or nil when the failure had none.
      getter code : Int64?

      # Additional information the server attached to the error, or nil.
      getter data : JSON::Any?

      # :nodoc:
      def initialize(message : String? = nil, *, code : Int? = nil, data : JSON::Any? = nil,
                     response : CrystalLLM::Transport::Response? = nil, provider : String? = nil,
                     provider_message : String? = nil, error_code : String | Int | Nil = code,
                     redact : Bool? = nil, cause : Exception? = nil)
        @code = code.try(&.to_i64)
        @data = data
        super(message, response: response, provider: provider, provider_message: provider_message,
          error_code: error_code, redact: redact, cause: cause)
      end

      private def redacted_source : String
        "The MCP server"
      end
    end
  end
end
