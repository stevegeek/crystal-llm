# ported from lib/ruby_llm/mcp/client.rb @ ruby_llm 2.2.3
require "json"
require "uuid"
require "./error"
require "./session_expired"
require "./transport"

module CrystalLLM
  class MCP
    # Speaks JSON-RPC to one MCP server over a transport. It speaks the
    # 2026-07-28 revision and falls back to the initialize handshake for
    # servers that predate it, declaring only its extensions so those servers
    # never call back. A server that rejects 2026-07-28 while listing it gets
    # the request once more; one that rejects it while listing a revision
    # from LEGACY_VERSIONS, or without listing any, gets the handshake
    # instead; one that answers the handshake with a revision missing from
    # LEGACY_VERSIONS is disconnected.
    #
    # Servers that predate 2026-07-28 may announce that their tools, prompts,
    # or resources changed on the stream of any request. Those notifications
    # reach the block given to `new` once the request is answered, so the
    # block can make requests of its own. `listen` opens a subscription for
    # them instead: subscriptions/listen on newer servers, resources/subscribe
    # and the session's own stream on older ones, which never announce the
    # status of tasks. Their subscription counts as acknowledged once a ping
    # confirms the session, starting a new one if it ended.
    #
    # An MCP builds its own client. Applications use one only to read `meta`,
    # when they send a server requests of their own.
    class Client
      alias Message = Transport::Message

      # :nodoc:
      VERSION = "2026-07-28"
      # :nodoc:
      LEGACY_VERSIONS = %w[2025-11-25 2025-06-18 2025-03-26 2024-11-05]
      # :nodoc:
      UNSUPPORTED_VERSION = -32_022_i64
      # :nodoc:
      MODERN_ERRORS = [-32_020_i64, -32_021_i64, UNSUPPORTED_VERSION]
      # :nodoc:
      METHOD_NOT_FOUND = -32_601_i64
      # :nodoc:
      DISCOVERY_TIMEOUT = 10.0
      # :nodoc:
      PAGE_LIMIT = 1_000
      # :nodoc:
      ACKNOWLEDGED = "notifications/subscriptions/acknowledged"
      # :nodoc:
      CHANGES = %w[
        notifications/tools/list_changed notifications/prompts/list_changed
        notifications/resources/list_changed notifications/resources/updated
      ]

      # How a subscription ended: with the notification that cancelled it,
      # where ruby_llm throws it.
      private class Ended < Exception
        getter notification : Message

        def initialize(@notification : Message)
          super("The subscription ended")
        end
      end

      # The answer to a request the server sends: CrystalLLM only answers
      # pings.
      #
      # :nodoc:
      def self.reply(request : Message) : Message
        id = request["id"]? || JSON::Any.new(nil)
        if Support::JSONValue.string?(request["method"]?) == "ping"
          {"jsonrpc" => JSON::Any.new("2.0"), "id" => id, "result" => JSON::Any.new({} of String => JSON::Any)}
        else
          error = {"code" => JSON::Any.new(METHOD_NOT_FOUND), "message" => JSON::Any.new("Method not found")}
          {"jsonrpc" => JSON::Any.new("2.0"), "id" => id, "error" => JSON::Any.new(error)}
        end
      end

      # The revision the session speaks, once connected.
      #
      # :nodoc:
      getter version : String?

      @capabilities : Message
      @on_change : Proc(Message, Nil)?
      @connecting : Mutex
      @subscribed : Array(String)
      @server : Message? = nil
      @version : String? = nil

      # :nodoc:
      def initialize(@transport : Transport?, *, capabilities : Message = {} of String => JSON::Any,
                     &on_change : Message ->)
        @capabilities = capabilities
        @on_change = on_change.as(Proc(Message, Nil)?)
        @connecting = Mutex.new
        @subscribed = [] of String
      end

      # :ditto:
      def initialize(@transport : Transport?, *, capabilities : Message = {} of String => JSON::Any)
        @capabilities = capabilities
        @on_change = nil
        @connecting = Mutex.new
        @subscribed = [] of String
      end

      # :nodoc:
      def server : Message
        @connecting.synchronize { @server ||= discover || handshake }
      end

      # :nodoc:
      def request(method : String, params : Message = {} of String => JSON::Any, *,
                  headers : Hash(String, String) = {} of String => String,
                  on_notification : Proc(Message, Nil)? = nil) : Message
        server
        call(method, params, headers: headers, on_notification: on_notification)
      rescue error : SessionExpired
        reconnect(error.session)
        call(method, params, headers: headers, on_notification: on_notification)
      end

      # :ditto:
      def request(method : String, params : Message = {} of String => JSON::Any, *,
                  headers : Hash(String, String) = {} of String => String, &on_notification : Message ->) : Message
        request(method, params, headers: headers, on_notification: on_notification)
      end

      # :nodoc:
      def list(method : String, key : String) : Array(JSON::Any)
        page = request(method)
        items = page[key]?.try(&.as_a?).try(&.dup) || [] of JSON::Any
        PAGE_LIMIT.times do
          cursor = page["nextCursor"]?
          break unless cursor?(cursor)

          page = request(method, {"cursor" => cursor.not_nil!})
          items.concat(page[key]?.try(&.as_a?) || [] of JSON::Any)
        end
        if cursor?(page["nextCursor"]?)
          raise Error.new("The server did not finish #{method} in #{PAGE_LIMIT} pages")
        end

        items
      end

      # Subscribes to *changes*, a subscriptions/listen filter, and yields each
      # notification of the subscription, starting with the server's
      # acknowledgment. Returns when the server ends the subscription and
      # raises Error when it refuses one or the stream breaks.
      #
      # :nodoc:
      def listen(changes : Message, &block : Message ->) : Message?
        server
        unless transport.responds_to?(:listen)
          raise ConfigurationError.new("The MCP transport does not respond to listen")
        end

        modern? ? subscribe(changes, &block) : listen_to_session(changes, &block)
      end

      # Ends the subscriptions the transport keeps open, where it can.
      #
      # :nodoc:
      def interrupt : Nil
        listener = transport
        listener.interrupt if listener.responds_to?(:interrupt)
      end

      # :nodoc:
      def modern? : Bool
        version == VERSION
      end

      # :nodoc:
      def close : Nil
        @connecting.synchronize do
          transport.close
          @server = nil
          @version = nil
          @subscribed = [] of String
        end
      end

      # Returns the `_meta` the client adds to every request it sends a server
      # on the 2026-07-28 revision: the revision, the client's name and
      # version, and its capabilities. Merge it into requests you send the
      # server yourself, so they describe the client the same way:
      #
      #     meta = CrystalLLM::MCP::Client.new(transport).meta
      #     # => {"io.modelcontextprotocol/protocolVersion" => "2026-07-28",
      #     #     "io.modelcontextprotocol/clientInfo" => {"name" => "crystal_llm", "version" => "..."},
      #     #     "io.modelcontextprotocol/clientCapabilities" => {}}
      #
      # Servers on an older revision get none of these fields: they learn the
      # same from the initialize handshake.
      def meta : Message
        {
          "io.modelcontextprotocol/protocolVersion"    => JSON::Any.new(VERSION),
          "io.modelcontextprotocol/clientInfo"         => JSON::Any.new(client_info),
          "io.modelcontextprotocol/clientCapabilities" => JSON::Any.new(@capabilities),
        }
      end

      # A cursor Ruby counts as present: neither missing, null, nor false.
      private def cursor?(cursor : JSON::Any?) : Bool
        !cursor.nil? && !cursor.raw.nil? && cursor.raw != false
      end

      private def transport : Transport
        @transport || raise ConfigurationError.new("The MCP client has no transport")
      end

      private def discover : Message?
        @version = VERSION
        result = call("server/discover", timeout: DISCOVERY_TIMEOUT)
        versions = result["supportedVersions"]?.try(&.as_a?) || [] of JSON::Any
        result if versions.any? { |supported| supported.as_s? == VERSION }
      rescue error : Error
        raise error if MODERN_ERRORS.includes?(error.code) && !predates_revision?(error)

        nil
      end

      private def handshake : Message
        @version = nil
        params = {
          "protocolVersion" => JSON::Any.new(LEGACY_VERSIONS.first),
          "capabilities"    => JSON::Any.new(@capabilities.select { |key, _| key == "extensions" }),
          "clientInfo"      => JSON::Any.new(client_info),
        }
        result = call("initialize", params)
        version = Support::JSONValue.string?(result["protocolVersion"]?)
        unless version && LEGACY_VERSIONS.includes?(version)
          transport.close
          shown = result["protocolVersion"]?.try { |value| value.as_s? || value.to_json }
          raise Error.new("The server answered with protocol version #{shown}, " \
                          "which CrystalLLM does not speak")
        end

        @version = version
        @subscribed = [] of String
        transport.notify(message("notifications/initialized"), version: version)
        result
      end

      private def call(method : String, params : Message = {} of String => JSON::Any, *, timeout : Float64? = nil,
                       headers : Hash(String, String) = {} of String => String, retried : Bool = false,
                       on_notification : Proc(Message, Nil)? = nil) : Message
        request = message(method, params, id: UUID.random.to_s)
        answer(exchange(request, timeout: timeout, headers: headers, on_notification: on_notification))
      rescue error : Error
        raise error if retried || !offers_version?(error)

        call(method, params, timeout: timeout, headers: headers, retried: true, on_notification: on_notification)
      end

      private def exchange(request : Message, *, timeout : Float64?, headers : Hash(String, String),
                           on_notification : Proc(Message, Nil)?) : Message
        changes = [] of Message
        begin
          handler = ->(notification : Message) do
            if CHANGES.includes?(Support::JSONValue.string?(notification["method"]?))
              changes << notification
            else
              on_notification.try(&.call(notification))
            end
            nil
          end
          transport.request(request, version: version, timeout: timeout, headers: headers, &handler)
        rescue error : CancelledError
          cancel(request)
          raise error
        ensure
          changes.each { |change| @on_change.try(&.call(change)) }
        end
      end

      private def subscribe(changes : Message, &block : Message ->) : Message?
        request = message("subscriptions/listen", {"notifications" => JSON::Any.new(changes)}, id: UUID.random.to_s)
        listener = transport
        raise ConfigurationError.new("The MCP transport does not respond to listen") unless listener.responds_to?(:listen)

        ending = begin
          listener.listen(request, version: version) do |notification|
            raise Ended.new(notification) if cancels?(notification, request)

            block.call(notification)
            nil
          end
        rescue ended : Ended
          ended.notification
        end
        ending.try { |response| answer(response) }
      rescue error : CancelledError
        cancel(request) if request
        raise error
      end

      private def listen_to_session(changes : Message, &block : Message ->) : Message?
        uris = Support::JSONValue.strings(changes["resourceSubscriptions"]?)
        (@subscribed - uris).each { |uri| request("resources/unsubscribe", {"uri" => JSON::Any.new(uri)}) }
        uris.each { |uri| request("resources/subscribe", {"uri" => JSON::Any.new(uri)}) }
        @subscribed = uris
        request("ping")
        listened = changes.reject { |key, _| key == "taskIds" }
        acknowledged = {"notifications" => JSON::Any.new(listened)}
        block.call({"method" => JSON::Any.new(ACKNOWLEDGED), "params" => JSON::Any.new(acknowledged)})
        listener = transport
        raise ConfigurationError.new("The MCP transport does not respond to listen") unless listener.responds_to?(:listen)

        listener.listen(nil, version: version) { |notification| block.call(notification); nil }
      rescue error : SessionExpired
        reconnect(error.session)
        raise error
      end

      private def reconnect(expired : Transport::Session) : Nil
        @connecting.synchronize do
          @server = handshake if @server.nil? || same_session?(transport.session, expired)
        end
      end

      private def same_session?(current : Transport::Session, expired : Transport::Session) : Bool
        return current.nil? && expired.nil? if current.nil? || expired.nil?

        current.same?(expired)
      end

      private def cancels?(notification : Message, request : Message) : Bool
        Support::JSONValue.string?(notification["method"]?) == "notifications/cancelled" &&
          Support::JSONValue.dig?(notification, "params", "requestId") == request["id"]?
      end

      private def cancel(request : Message) : Nil
        params = {"requestId" => request["id"]? || JSON::Any.new(nil)}
        transport.cancel(message("notifications/cancelled", params), version: version)
      end

      private def answer(response : Message) : Message
        if error = response["error"]?.try(&.as_h?)
          raise Error.new(provider_message: Support::JSONValue.string?(error["message"]?),
            code: Support::JSONValue.integer?(error["code"]?), data: error["data"]?)
        end

        Support::JSONValue.hash?(response["result"]?) || {} of String => JSON::Any
      end

      private def offers_version?(error : Error) : Bool
        modern? && error.code == UNSUPPORTED_VERSION && supported_versions(error).includes?(VERSION)
      end

      private def predates_revision?(error : Error) : Bool
        return false unless error.code == UNSUPPORTED_VERSION

        supported = supported_versions(error)
        supported.empty? || supported.any? { |version| LEGACY_VERSIONS.includes?(version) }
      end

      private def supported_versions(error : Error) : Array(String)
        supported = error.data.try(&.as_h?).try(&.["supported"]?)
        return [] of String if supported.nil? || supported.raw.nil?

        (supported.as_a? || [supported]).map { |version| version.as_s? || version.to_json }
      end

      private def message(method : String, params : Message = {} of String => JSON::Any, *,
                          id : String? = nil) : Message
        if modern?
          own = Support::JSONValue.hash?(params["_meta"]?) || {} of String => JSON::Any
          params = params.merge({"_meta" => JSON::Any.new(meta.merge(own))})
        end
        message = {"jsonrpc" => JSON::Any.new("2.0")}
        message["id"] = JSON::Any.new(id) if id
        message["method"] = JSON::Any.new(method)
        message["params"] = JSON::Any.new(params)
        message
      end

      private def client_info : Message
        {"name" => JSON::Any.new("crystal_llm"), "version" => JSON::Any.new(CrystalLLM::VERSION)}
      end
    end
  end
end
