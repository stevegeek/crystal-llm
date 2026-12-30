# ported from lib/ruby_llm/mcp/client.rb @ ruby_llm 2.3.0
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
    # reach the block given to `new` once the request is answered and the
    # client connected, so the block can make requests of its own. `listen` opens a subscription for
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
      @connecting_fiber : Fiber? = nil
      @changes : Array(Message)
      @subscribed : Array(String)
      @server : Message? = nil
      @version : String? = nil

      # :nodoc:
      def initialize(@transport : Transport?, *, capabilities : Message = {} of String => JSON::Any,
                     &on_change : Message ->)
        @capabilities = capabilities
        @on_change = on_change.as(Proc(Message, Nil)?)
        @connecting = Mutex.new
        @changes = [] of Message
        @subscribed = [] of String
      end

      # :ditto:
      def initialize(@transport : Transport?, *, capabilities : Message = {} of String => JSON::Any)
        @capabilities = capabilities
        @on_change = nil
        @connecting = Mutex.new
        @changes = [] of Message
        @subscribed = [] of String
      end

      # Discovery, pagination and reconnections of a subscription must all use
      # the sign-in that started the operation. nil for a transport that is
      # not HTTP.
      #
      # :nodoc:
      def request_options : HTTP::Options?
        http.try(&.request_options)
      end

      # :nodoc:
      def server(options : HTTP::Options? = request_options) : Message
        connecting do
          if @server && (http = self.http) && options && http.switching?(options)
            @server = handshake(options)
          end
          @server ||= discover(options) || handshake(options)
        end
      end

      # :nodoc:
      def request(method : String, params : Message = {} of String => JSON::Any, *,
                  headers : Hash(String, String) = {} of String => String,
                  options : HTTP::Options? = request_options,
                  on_notification : Proc(Message, Nil)? = nil) : Message
        server(options)
        call(method, params, headers: headers, options: options, on_notification: on_notification)
      rescue error : SessionExpired
        reconnect(error.session, options)
        call(method, params, headers: headers, options: options, on_notification: on_notification)
      end

      # :ditto:
      def request(method : String, params : Message = {} of String => JSON::Any, *,
                  headers : Hash(String, String) = {} of String => String,
                  options : HTTP::Options? = request_options, &on_notification : Message ->) : Message
        request(method, params, headers: headers, options: options, on_notification: on_notification)
      end

      # :nodoc:
      def list(method : String, key : String) : Array(JSON::Any)
        options = request_options
        page = request(method, options: options)
        items = page[key]?.try(&.as_a?).try(&.dup) || [] of JSON::Any
        PAGE_LIMIT.times do
          cursor = page["nextCursor"]?
          break unless cursor?(cursor)

          page = request(method, {"cursor" => cursor.not_nil!}, options: options)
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
      def listen(changes : Message, options : HTTP::Options? = request_options, &block : Message ->) : Message?
        server(options)
        unless transport.responds_to?(:listen)
          raise ConfigurationError.new("The MCP transport does not respond to listen")
        end

        modern? ? subscribe(changes, options, &block) : listen_to_session(changes, options, &block)
      end

      # Ends what *fiber*, a listener's, waits for in the transport, where it
      # can. Crystal-only: ruby_llm raises in the listener's thread.
      #
      # :nodoc:
      def interrupt(fiber : Fiber) : Nil
        http.try(&.interrupt(fiber))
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

      protected def http : HTTP?
        transport = @transport
        transport if transport.is_a?(HTTP)
      end

      # Runs the block with the connection to itself, and announces the
      # changes that arrived meanwhile once it is free again, so what hears
      # them can make requests of its own.
      private def connecting(& : -> T) : T forall T
        changes = [] of Message
        result = @connecting.synchronize do
          @changes = changes
          @connecting_fiber = Fiber.current
          begin
            yield
          ensure
            @connecting_fiber = nil
          end
        end
        announce(changes)
        result
      end

      private def announce(changes : Array(Message)) : Nil
        changes.each { |change| @on_change.try(&.call(change)) }
      end

      private def discover(options : HTTP::Options?) : Message?
        @version = VERSION
        result = call("server/discover", timeout: DISCOVERY_TIMEOUT, options: options)
        versions = result["supportedVersions"]?.try(&.as_a?) || [] of JSON::Any
        result if versions.any? { |supported| supported.as_s? == VERSION }
      rescue error : Error
        raise error if MODERN_ERRORS.includes?(error.code) && !predates_revision?(error)

        nil
      end

      private def handshake(options : HTTP::Options?) : Message
        http = self.http
        @server = nil unless http
        @version = nil unless @server
        params = {
          "protocolVersion" => JSON::Any.new(LEGACY_VERSIONS.first),
          "capabilities"    => JSON::Any.new(@capabilities.select { |key, _| key == "extensions" }),
          "clientInfo"      => JSON::Any.new(client_info),
        }
        initialized = message("notifications/initialized")
        result = if http
                   initialize_http(http, params, (options || http.request_options).copy_with(initialized: initialized))
                 else
                   call("initialize", params)
                 end
        version = Support::JSONValue.string?(result["protocolVersion"]?)
        unless version && LEGACY_VERSIONS.includes?(version)
          # HTTP already discarded any allocation from this response. Its
          # active session may still be serving an earlier account.
          transport.close unless http
          shown = result["protocolVersion"]?.try { |value| value.as_s? || value.to_json }
          raise Error.new("The server answered with protocol version #{shown}, " \
                          "which CrystalLLM does not speak")
        end

        @version = version
        @subscribed = [] of String
        finish_handshake(initialized) unless http
        result
      end

      private def initialize_http(http : HTTP, params : Message, options : HTTP::Options) : Message
        previous = http.session_key
        begin
          call("initialize", params, options: options)
        rescue error : Exception
          # The old session's DELETE can raise after the new handshake
          # succeeded. Keep the metadata of the session HTTP actually owns.
          unless same_session?(previous, http.session_key)
            @server = http.session_server
            @version = Support::JSONValue.string?(@server.try(&.["protocolVersion"]?))
            @subscribed = [] of String
          end
          raise error
        end
      end

      # The server may have allocated a session already. Do not retain it for
      # discovery or overwrite it on another attempt if the last send fails.
      private def finish_handshake(initialized : Message) : Nil
        transport.notify(initialized, version: version)
      rescue error : Exception
        @version = nil
        Support::Cancellation.watch(nil) { transport.close }
        raise error
      end

      private def call(method : String, params : Message = {} of String => JSON::Any, *, timeout : Float64? = nil,
                       headers : Hash(String, String) = {} of String => String, options : HTTP::Options? = nil,
                       retried : Bool = false, on_notification : Proc(Message, Nil)? = nil) : Message
        request = message(method, params, id: UUID.random.to_s)
        answer(exchange(request, timeout: timeout, headers: headers, options: options, on_notification: on_notification))
      rescue error : Error
        raise error if retried || !offers_version?(error)

        call(method, params, timeout: timeout, headers: headers, options: options, retried: true,
          on_notification: on_notification)
      end

      private def exchange(request : Message, *, timeout : Float64?, headers : Hash(String, String),
                           options : HTTP::Options?, on_notification : Proc(Message, Nil)?) : Message
        handshake = request["method"]?.try(&.as_s?) == "initialize"
        http = self.http
        if http.nil? || options.nil? || handshake
          return transmit(request, version: handshake ? nil : version, timeout: timeout, headers: headers,
            options: options, on_notification: on_notification)
        end

        http.with_session(options) do |session, revision, key|
          if options.pinned && !same_session?(options.subscription, key)
            raise SessionExpired.new("MCP session changed", session: options.session)
          end

          transmit(request, version: revision || version, timeout: timeout, headers: headers,
            options: options.copy_with(session: session, pinned: true), on_notification: on_notification)
        end
      end

      private def transmit(request : Message, *, version : String?, timeout : Float64?,
                           headers : Hash(String, String), options : HTTP::Options?,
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
          if (http = self.http) && options
            http.request(request, version: version, timeout: timeout, headers: headers, options: options, &handler)
          else
            transport.request(request, version: version, timeout: timeout, headers: headers, &handler)
          end
        rescue error : CancelledError
          abandon(request, version, options)
          raise error
        ensure
          @connecting_fiber == Fiber.current ? @changes.concat(changes) : announce(changes)
        end
      end

      private def subscribe(changes : Message, options : HTTP::Options?, &block : Message ->) : Message?
        revision = version
        request = message("subscriptions/listen", {"notifications" => JSON::Any.new(changes)}, id: UUID.random.to_s)
        abandoned = true # ameba:disable Lint/UselessAssign
        begin
          ending = begin
            open_stream(request, revision, options) do |notification|
              raise Ended.new(notification) if cancels?(notification, request)

              block.call(notification)
              nil
            end
          rescue ended : Ended
            ended.notification
          rescue error : CrystalLLM::Error | CrystalLLM::Transport::HTTPError | IO::Error | OpenSSL::Error
            abandoned = false # ameba:disable Lint/UselessAssign
            raise error
          end
          abandoned = false
          ending.try { |response| answer(response) }
        ensure
          abandon(request, revision, options) if abandoned
        end
      end

      private def open_stream(request : Message?, version : String?, options : HTTP::Options?,
                              &block : Message ->) : Message?
        if (http = self.http) && options
          return http.listen(request, version: version, options: options, &block)
        end

        listener = transport
        raise ConfigurationError.new("The MCP transport does not respond to listen") unless listener.responds_to?(:listen)

        listener.listen(request, version: version, &block)
      end

      # Tells the server the request no longer matters. What cancelled it does
      # not cancel this.
      private def abandon(request : Message, version : String?, options : HTTP::Options?) : Nil
        params = {"requestId" => request["id"]? || JSON::Any.new(nil)}
        notification = message("notifications/cancelled", params)
        Support::Cancellation.watch(nil) do
          if (http = self.http) && options
            http.cancel(notification, version: version, options: options)
          else
            transport.cancel(notification, version: version)
          end
        end
      rescue error : CrystalLLM::Error | CrystalLLM::Transport::HTTPError | IO::Error | OpenSSL::Error
        CrystalLLM.logger.debug { "Could not cancel #{request["method"]?.try(&.as_s?)}: #{error.message}" }
      end

      # Subscriptions belong to one legacy session. Restart all of the setup
      # if it expires before acknowledgment, including earlier URIs.
      private def listen_to_session(changes : Message, options : HTTP::Options?, &block : Message ->) : Message?
        uris = Support::JSONValue.strings(changes["resourceSubscriptions"]?)
        listened = changes.reject { |key, _| key == "taskIds" }
        acknowledgment = {
          "method" => JSON::Any.new(ACKNOWLEDGED),
          "params" => JSON::Any.new({"notifications" => JSON::Any.new(listened)}),
        }
        retried = false
        loop do
          abandoned = true # ameba:disable Lint/UselessAssign
          acknowledged = streaming = false
          subscribed = @subscribed
          setup = nil.as(HTTP::Options?)
          begin
            setup = subscription_options(options)
            subscribe_resources(subscribed, uris, setup)
            acknowledged = true # ameba:disable Lint/UselessAssign
            block.call(acknowledgment)
            streaming = true # ameba:disable Lint/UselessAssign
            open_stream(nil, version, setup, &block)
            abandoned = false # ameba:disable Lint/UselessAssign
            return
          rescue error : SessionExpired
            abandoned = false
            recover_subscription(error, subscribed, options)
            raise error if acknowledged || retried

            retried = true
          rescue error : CrystalLLM::Error | CrystalLLM::Transport::HTTPError | IO::Error | OpenSSL::Error
            abandoned = !streaming
            raise error
          ensure
            unsubscribe(subscribed, setup) if abandoned && @subscribed.same?(subscribed)
          end
        end
      end

      private def recover_subscription(error : SessionExpired, subscribed : Array(String),
                                       options : HTTP::Options?) : Nil
        # Wait for any handoff to finish before checking whether the expired
        # subscription still belongs to the active session.
        connecting do
          raise error if @server.nil?

          if @subscribed.same?(subscribed) && same_session?(session_key, error.session)
            @server = handshake(options)
          end
          nil
        end
      end

      private def subscription_options(options : HTTP::Options?) : HTTP::Options?
        http.try { |http| http.subscription_options(options || http.request_options) }
      end

      private def subscribe_resources(subscribed : Array(String), uris : Array(String), setup : HTTP::Options?) : Nil
        (subscribed - uris).each do |uri|
          call("resources/unsubscribe", {"uri" => JSON::Any.new(uri)}, options: setup)
          subscribed.delete(uri)
        end
        uris.each do |uri|
          call("resources/subscribe", {"uri" => JSON::Any.new(uri)}, options: setup)
          subscribed << uri unless subscribed.includes?(uri)
        end
        call("ping", options: setup)
      end

      private def unsubscribe(subscribed : Array(String), setup : HTTP::Options?) : Nil
        Support::Cancellation.watch(nil) do
          subscribed.reject! { |uri| unsubscribed?(uri, setup) }
        end
      end

      private def unsubscribed?(uri : String, setup : HTTP::Options?) : Bool
        params = {"uri" => JSON::Any.new(uri)}
        setup ? call("resources/unsubscribe", params, options: setup) : request("resources/unsubscribe", params)
        true
      rescue error : CrystalLLM::Error | CrystalLLM::Transport::HTTPError | IO::Error | OpenSSL::Error
        CrystalLLM.logger.debug { "Could not unsubscribe from resources: #{error.message}" }
        false
      end

      private def session_key : Transport::Session
        http = self.http
        http ? http.session_key : transport.session
      end

      private def reconnect(expired : Transport::Session, options : HTTP::Options?) : Nil
        connecting do
          @server = handshake(options) if @server.nil? || same_session?(session_key, expired)
          nil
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
