# ported from lib/ruby_llm/mcp/session_expired.rb @ ruby_llm 2.2.3
require "./error"

module CrystalLLM
  class MCP
    # Raised by a transport when the session of a server that predates
    # 2026-07-28 has ended, so the client starts a new one: the server
    # answered 404, or its stdio process exited. *session* is the session
    # that ended, as the transport's `session` reader returned it.
    #
    # :nodoc:
    class SessionExpired < Error
      getter session : Transport::Session

      def initialize(message : String? = nil, *, @session : Transport::Session = nil)
        super(message)
      end
    end
  end
end
