# Crystal-only file (no ruby_llm counterpart): the contract of an MCP
# transport, which ruby_llm duck-types.
require "json"

module CrystalLLM
  class MCP
    # Carries an MCP server's JSON-RPC messages. `MCP::HTTP` (Streamable
    # HTTP) and `MCP::Stdio` (a child process) are the two CrystalLLM
    # provides; subclass it to reach a server any other way, such as
    # through a tunnel, and hand it to `MCP.transport`.
    #
    # ruby_llm takes any object that responds to `request`, `notify`,
    # `cancel`, and `close`. Crystal has no duck typing, so those are the
    # abstract methods of this class. Messages are Hashes with String keys,
    # as they travel on the wire.
    #
    # - `request(message, version:, timeout:, headers:)` sends a JSON-RPC
    #   request and returns the response, yielding any notifications the
    #   server sends meanwhile. *timeout* is nil unless CrystalLLM needs a
    #   shorter one than the transport's own, and *headers* holds the tool
    #   arguments the server asks to receive as `Mcp-Param-*` HTTP headers.
    # - `notify(message, version:)` and `cancel(notification, version:)`
    #   send a notification.
    # - `close` releases the connection until the next request.
    #
    # Raise `CrystalLLM::ConnectionError` when the server cannot be reached.
    # The transport handles its own authentication and timeouts.
    abstract class Transport
      # Stands for one handshake over HTTP. The server's session ID is
      # optional, so its value alone cannot identify the handshake a
      # subscription belongs to. ruby_llm uses a bare `Object`.
      #
      # :nodoc:
      class SessionKey
      end

      # What identifies the session of a server that predates 2026-07-28:
      # the ID an HTTP server gave it, the key of its handshake, or the
      # process a stdio server runs in.
      alias Session = String | Process | SessionKey | Nil

      alias Message = Hash(String, JSON::Any)

      abstract def request(message : Message, *, version : String?, timeout : Float64?,
                           headers : Hash(String, String), &on_notification : Message ->) : Message

      abstract def notify(message : Message, *, version : String?) : Nil

      abstract def cancel(notification : Message, *, version : String?) : Nil

      abstract def close : Nil

      # A transport that can listen for a server's changes also defines
      # `listen(message : Message?, *, version : String?, &on_message :
      # Message ->) : Message?`: it subscribes with *message*, a
      # subscriptions/listen request, and yields each message of the
      # subscription until the server ends it, returning its answer. Without
      # *message*, it yields the changes the session of a server that
      # predates 2026-07-28 announces. `MCP#listen` raises
      # ConfigurationError for a transport without it.

      # The session of a server that predates 2026-07-28, or nil.
      def session : Session
        nil
      end
    end
  end
end
