# ported from lib/ruby_llm/mcp/insufficient_scope_error.rb @ ruby_llm 2.3.0
require "../error"

module CrystalLLM
  class MCP
    # Raised when an MCP server refuses a request because the token lacks a
    # scope it needs. The message carries the server's reason, and `scopes`
    # the scopes it asked for. CrystalLLM never widens a grant by itself: to
    # grant them, send the user through `MCP#authorization_url` again.
    #
    #     begin
    #       chat.ask "List the open issues in my repository"
    #     rescue error : CrystalLLM::MCP::InsufficientScopeError
    #       error.message # => "api.example.com refused the request: Additional scopes required: repo"
    #       error.scopes  # => ["repo"]
    #     end
    class InsufficientScopeError < ForbiddenError
      # The scopes the server's challenge asked for, as Strings. Empty when it
      # named none.
      getter scopes : Array(String)

      # :nodoc:
      def initialize(message : String? = nil, *, @scopes : Array(String) = [] of String,
                     response : CrystalLLM::Transport::Response? = nil, provider : String? = nil,
                     provider_message : String? = nil, error_code : String | Int | Nil = nil)
        super(message, response: response, provider: provider, provider_message: provider_message,
          error_code: error_code)
      end
    end
  end
end
