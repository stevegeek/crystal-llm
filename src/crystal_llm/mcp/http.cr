# ported from lib/ruby_llm/mcp/http.rb @ ruby_llm 2.3.0
require "base64"
require "json"
require "uri"
require "uuid"
require "./client"
require "./transport"

module CrystalLLM
  class MCP
    # Streamable HTTP. Every message is its own POST, answered with a JSON
    # body or with an event stream that carries the request's notifications
    # before its response. Plain HTTP is only allowed on loopback addresses
    # unless *allow_http* opts in, URLs cannot carry credentials, and
    # redirects are never followed. A cancelled chat closes the stream, which
    # is how 2026-07-28 cancels a request. Servers that predate it may keep a
    # session, which ends with a DELETE when the transport closes.
    #
    # When a stream ends before the response, 2026-07-28 sends the request
    # again with a new ID, unless it is a tool call that *idempotent* does not
    # vouch for, since the server may have run it. Older servers resume the
    # stream from its last event ID after the wait they ask for. Either
    # happens a few times at most.
    #
    # A subscription's stream stays open, so it gets a connection of its own:
    # callbacks it runs can make requests of their own. Servers need not send
    # anything while nothing changes, so that connection waits a day for the
    # next byte instead of the request timeout, which is how long a
    # connection that died silently goes unnoticed. Older servers send
    # changes on the session's event stream instead.
    #
    # A server's own requests, on any stream, are answered right away on
    # another connection: pings with a result, the rest with method not
    # found, so a server never waits on CrystalLLM.
    #
    # Divergence: Faraday's errors are the transport's own. A failed status is
    # a `CrystalLLM::Transport::HTTPError`, a connection that failed an `IO::Error` or an
    # `OpenSSL::Error`, and a timeout an `IO::TimeoutError`. There is one
    # adapter, so nothing depends on which one is configured. The keywords
    # that keep an operation in one sign-in and one session travel as an
    # `Options`, and `interrupt` ends what a listener's fiber reads, since
    # nothing can raise into a fiber.
    #
    # :nodoc:
    class HTTP < Transport
      LOOPBACK_HOSTS    = %w[localhost 127.0.0.1 ::1]
      DISCOVERY_HEADERS = %w[x-account x-team x-workspace x-mcp-toolsets x-mcp-readonly]
      HEADER_SAFE       = /\A[\x21-\x7E](?:[\x20-\x7E]*[\x21-\x7E])?\z/
      ENCODED_HEADER    = /\A=\?base64\?.*\?=\z/
      CLOSE_TIMEOUT     =      5
      LISTEN_TIMEOUT    = 86_400
      RECONNECTS        =      3
      RECONNECT_DELAY   =    1.0
      CHECK_INTERVAL    =    0.1
      URI_CHARACTERS    = /\A[A-Za-z0-9\-._~:\/?#\[\]@!$&'()*+,;=%]*\z/

      # The custom headers of a request, or what returns them for an HTTP
      # verb.
      alias Headers = Hash(String, String) | Proc(String, Hash(String, String))

      # Hears the authentication challenge of every rejected request.
      alias OnChallenge = Proc(OAuth::Challenge, Nil)

      # Answers whether the tool of a name may run again with the same
      # arguments.
      alias Idempotent = Proc(String?, Bool)

      # What keeps the sends of one operation together: the grant it started
      # with, and once *pinned*, the session it belongs to, which is nil
      # before a session starts. *initialized* is the notification that ends
      # a handshake.
      record Options,
        authorization : OAuth::Authorization? = nil,
        session : String? = nil,
        subscription : SessionKey? = nil,
        pinned : Bool = false,
        initialized : Message? = nil

      # A handshake with a server that predates 2026-07-28, the grant it was
      # made with, and the calls that still use it.
      private class ActiveSession
        getter id : String?
        getter authorization : OAuth::Authorization?
        getter server : Message?
        getter key : SessionKey?
        property calls : Int32 = 0
        property? retired : Bool = false

        def initialize(@id, @authorization, @server = nil, @key = nil)
        end

        def version : String?
          Support::JSONValue.string?(server.try(&.["protocolVersion"]?))
        end

        def grant_id : String?
          authorization.try(&.grant_id)
        end
      end

      # Only resolve routing and tool selection for an unauthenticated
      # challenge. Other header blocks may read credentials.
      def self.discovery_headers(headers : Hash(String, T), & : T -> String) : Hash(String, String) forall T
        headers.select { |name, _| DISCOVERY_HEADERS.includes?(name.downcase) }.transform_values { |value| yield value }
      end

      # Divergence: Crystal's `URI.parse` takes characters a URI cannot hold,
      # such as spaces, that Ruby's parser refuses, so those are refused here.
      def self.parse(url : String | URI) : URI
        return url if url.is_a?(URI)
        raise URI::Error.new unless url.matches?(URI_CHARACTERS)

        URI.parse(url)
      rescue URI::Error
        raise ArgumentError.new("The MCP server URL is malformed")
      end

      def self.secure?(url : String | URI) : Bool
        uri = parse(url)
        return false if uri.user || uri.password

        uri.scheme == "https" || (uri.scheme == "http" && loopback?(uri))
      end

      # Divergence: host names have no case, so LOCALHOST is loopback here.
      def self.loopback?(url : String | URI) : Bool
        LOOPBACK_HOSTS.includes?(parse(url).hostname.try(&.downcase))
      end

      # Returns whether *url* is a web page's address, an http or https one. A
      # server's page to visit must be, since anything else, such as a
      # javascript: address, would run in the app that links to it.
      def self.web?(url : String | URI | Nil) : Bool
        scheme = parse(url.to_s).scheme.try(&.downcase)
        scheme == "http" || scheme == "https"
      rescue ArgumentError
        false
      end

      # The session of a server that predates 2026-07-28: the ID the server
      # gave its session, or nil.
      def session : String?
        @active_session.try(&.id)
      end

      # The header is optional, so its value alone cannot identify the
      # handshake a subscription belongs to. Never send this key on the wire.
      def session_key : SessionKey?
        @active_session.try(&.key)
      end

      def session_server : Message?
        @active_session.try(&.server)
      end

      # Pins *options* to the active session.
      def subscription_options(options : Options) : Options
        active = @active_session || raise SessionExpired.new("#{@url.host} closed the session")
        options.copy_with(session: active.id, subscription: active.key, pinned: true)
      end

      @url : URI
      @headers : Headers
      @oauth : OAuth?
      @on_challenge : OnChallenge?
      @idempotent : Idempotent?
      @config : Configuration
      @timeout : Float64
      @connection : CrystalLLM::Transport::Connection::Client
      @active_session : ActiveSession?
      @session_lock : Mutex
      @reading : Array({Fiber, IO})
      @reading_lock : Mutex
      @streams : CrystalLLM::Transport::Connection::Client?
      @answers : CrystalLLM::Transport::Connection::Client?

      def initialize(url : String | URI, *, allow_http : Bool = false, headers : Headers = {} of String => String,
                     timeout : Float64? = nil, oauth : OAuth? = nil, on_challenge : OnChallenge? = nil,
                     idempotent : Idempotent? = nil, config : Configuration = CrystalLLM.config)
        @url = HTTP.parse(url)
        check_url(allow_http)

        @headers = headers
        @session_lock = Mutex.new
        @oauth = oauth
        @on_challenge = on_challenge
        @idempotent = idempotent
        @config = config
        @timeout = (timeout || config.request_timeout).to_f64
        @active_session = nil
        @connection = connect
        @reading = [] of {Fiber, IO}
        @reading_lock = Mutex.new
      end

      # The client may retry an RPC after the server replaces its session or
      # negotiates a protocol version. Keep those sends in the same grant.
      def request_options : Options
        Options.new(authorization: @oauth.try(&.authorization))
      end

      def switching?(options : Options) : Bool
        switching?(options.authorization, @active_session)
      end

      private def switching?(authorization : OAuth::Authorization?, active : ActiveSession?) : Bool
        return false unless active && active.grant_id != authorization.try(&.grant_id)
        raise UnauthorizedError.new("MCP session belongs to a later sign-in") unless authorization.try(&.current?)

        true
      end

      # Keep the actual session alive through cancellation. A sign-in can
      # start a successor while this call is still waiting for its answer.
      # Yields the session's ID, version, and key.
      def with_session(options : Options, & : String?, String?, SessionKey? -> T) : T forall T
        active = @session_lock.synchronize do
          current = session_for(options.authorization)
          current.calls += 1 if current
          current
        end
        begin
          yield active.try(&.id), active.try(&.version), active.try(&.key)
        rescue error : SessionExpired
          raise error unless active

          raise SessionExpired.new(error.message.to_s, session: active.key)
        ensure
          release_session(active) if active
        end
      end

      def request(message : Message, *, version : String?, timeout : Float64? = nil,
                  headers : Hash(String, String) = {} of String => String, options : Options = request_options,
                  &on_notification : Message ->) : Message
        authorization = options.authorization
        handshake = Support::JSONValue.string?(message["method"]?) == "initialize"
        session = session_id(options) unless handshake
        limit = timeout || @timeout
        stream = post(message, version: version, timeout: limit, params: headers, authorization: authorization,
          session: session, on_notification: on_notification)
        RECONNECTS.times do
          if version == Client::VERSION
            break unless resend?(stream, message)

            fresh = message.merge({"id" => JSON::Any.new(UUID.random.to_s)})
            stream = post(fresh, version: version, timeout: limit, params: headers, authorization: authorization,
              session: session, on_notification: on_notification)
          else
            break unless resumable?(stream, limit)

            stream = resume(stream, version: version, timeout: limit, authorization: authorization, session: session,
              on_notification: on_notification)
          end
        end
        remember(stream, authorization, options.initialized) if handshake
        stream.answer || raise Error.new("#{@url.host} did not answer #{message["method"]?.try(&.as_s?)}")
      end

      def notify(message : Message, *, version : String?, options : Options = request_options) : Nil
        post(message, version: version, authorization: options.authorization, session: session_id(options))
        nil
      end

      def cancel(notification : Message, *, version : String?, options : Options = request_options) : Nil
        options = options.copy_with(session: nil, pinned: true) if options.initialized
        notify(notification, version: version, options: options) unless version == Client::VERSION
      end

      def listen(message : Message?, *, version : String?, options : Options = request_options,
                 &on_message : Message ->) : Message?
        session = session_id(options)
        unless message
          subscription = options.pinned ? options.subscription : session_key
          read_session(session, subscription, version: version, authorization: options.authorization,
            on_notification: on_message)
          return
        end

        stream = post(message, version: version, authorization: options.authorization, session: session,
          connection: streams, on_notification: on_message)
        stream.answer || raise Error.new("#{@url.host} closed the subscription")
      end

      def close : Nil
        replace_session(nil)
      end

      # Closes what *fiber* is reading, which ends it: the Crystal form of the
      # CancelledError ruby_llm raises in a listener's thread. Requests a
      # callback of the listener makes are left to finish.
      def interrupt(fiber : Fiber) : Nil
        sockets = @reading_lock.synchronize { @reading.compact_map { |reader, socket| socket if reader == fiber } }
        sockets.each do |socket|
          socket.close
        rescue IO::Error | OpenSSL::Error
          nil
        end
      end

      # Keeps the socket *stream* is read from while something may cancel it.
      private def reading(stream : Stream, request : CrystalLLM::Transport::Request) : Nil
        return unless Support::Cancellation::CHECKPOINT.get

        fiber = Fiber.current
        request.options.on_open = ->(socket : IO) do
          stream.socket = socket
          @reading_lock.synchronize { @reading << {fiber, socket} }
          Support::Cancellation.check
          nil
        end
      end

      private def read(stream : Stream, & : -> CrystalLLM::Transport::Response) : Stream
        stream.read { yield }
      ensure
        if socket = stream.socket
          @reading_lock.synchronize { @reading.reject! { |_reader, open| open.same?(socket) } }
        end
      end

      private def session_id(options : Options) : String?
        options.pinned ? options.session : session_for(options.authorization).try(&.id)
      end

      private def release_session(active : ActiveSession) : Nil
        finished = @session_lock.synchronize do
          active.calls -= 1
          active.retired? && active.calls.zero?
        end
        delete_session(active) if finished
      end

      private def replace_session(replacement : ActiveSession?) : Nil
        finished = @session_lock.synchronize do
          previous = @active_session
          @active_session = replacement
          retire(previous, replacement) if previous && previous.id
        end
        delete_session(finished) if finished
      end

      # An explicit close ends the remote session immediately. Only an account
      # handoff waits for outstanding calls to finish.
      private def retire(previous : ActiveSession, replacement : ActiveSession?) : ActiveSession?
        return previous unless replacement
        # A fresh handshake with the same grant follows a 404. The server
        # already ended that session.
        return if previous.grant_id == replacement.grant_id

        previous.retired = true
        previous if previous.calls.zero?
      end

      private def delete_session(active : ActiveSession) : Nil
        response = @connection.delete(@url) do |request|
          active.version.try { |version| request.headers["MCP-Protocol-Version"] = version }
          active.id.try { |id| request.headers["Mcp-Session-Id"] = id }
          custom_headers("DELETE", active.authorization, cleanup: true).each do |name, value|
            request.headers[name] = value
          end
          request.options.timeout = CLOSE_TIMEOUT
        end
        responded(response.headers)
      rescue error : CrystalLLM::Transport::HTTPError
        responded(error.response.headers)
      rescue UnauthorizedError | ConnectionError
        CrystalLLM.logger.debug { "The session at #{@url.host} can no longer be deleted with its original sign-in" }
      rescue IO::Error | OpenSSL::Error
        nil
      end

      private def connect(read_timeout : Int32? = nil) : CrystalLLM::Transport::Connection::Client
        CrystalLLM::Transport::Connection.basic(@config, read_timeout: read_timeout)
      end

      private def check_url(allow_http : Bool) : Nil
        raise ArgumentError.new("MCP server URLs cannot carry credentials") if @url.user || @url.password
        return if HTTP.secure?(@url) || (allow_http && @url.scheme == "http")

        raise ArgumentError.new("MCP servers must use HTTPS, or plain HTTP on a loopback address. " \
                                "For a server on a network you trust, pass allow_http: true with the url")
      end

      private def post(message : Message, *, version : String?, authorization : OAuth::Authorization?,
                       session : String?, timeout : Float64? = nil,
                       params : Hash(String, String) = {} of String => String,
                       connection : CrystalLLM::Transport::Connection::Client = @connection,
                       recovered : Array(String) = [] of String,
                       on_notification : Proc(Message, Nil)? = nil) : Stream
        stream = Stream.new(message["id"]?, receiver(version, on_notification, authorization, session))
        begin
          read(stream) do
            connection.post(@url) do |request|
              headers(message, version, session, authorization).each { |name, value| request.headers[name] = value }
              params.each { |name, value| header_value(value).try { |encoded| request.headers["Mcp-Param-#{name}"] = encoded } }
              request.body = message.to_json
              reading(stream, request)
              stream.attach(request, timeout, default: @timeout)
            end
          end
          responded(stream.headers)
          stream
        rescue error : CrystalLLM::Transport::HTTPError
          response = error.response
          responded(response.headers)
          return stream.finish(response.headers) if answered?(stream)
          if expired?(response, message, session)
            raise SessionExpired.new("#{@url.host} ended the session", session: session)
          end

          if recovery = recover(response, recovered, authorization)
            return post(message, version: version, timeout: timeout, params: params, connection: connection,
              authorization: authorization, session: session, recovered: recovered + [recovery],
              on_notification: on_notification)
          end

          raise failure(response, stream)
        rescue error : IO::Error | OpenSSL::Error
          raise unanswered(error, stream)
        end
      end

      private def resume(stream : Stream, *, version : String?, timeout : Float64?,
                         authorization : OAuth::Authorization?, session : String?,
                         on_notification : Proc(Message, Nil)?) : Stream
        wait(stream.retry_after || RECONNECT_DELAY)
        resumed = Stream.new(stream.id, receiver(version, on_notification, authorization, session), resumed: stream)
        begin
          get(resumed, version: version, timeout: timeout, authorization: authorization, session: session,
            last_event_id: stream.last_event_id)
        rescue CrystalLLM::Transport::HTTPError | IO::Error | OpenSSL::Error
          resumed
        end
      end

      # Unlike finite RPCs a GET can stay open indefinitely. Let close send
      # DELETE immediately, and ignore buffered events from then on.
      private def read_session(session : String?, subscription : SessionKey?, *, version : String?,
                               authorization : OAuth::Authorization?, on_notification : Proc(Message, Nil)?) : Nil
        unless current_subscription?(subscription)
          raise SessionExpired.new("#{@url.host} changed the session", session: subscription)
        end

        receive = receiver(version, on_notification, authorization, session)
        guarded = ->(event : Message) do
          raise Stream::Abandoned.new unless current_subscription?(subscription)

          receive.call(event)
        end
        stream = Stream.new(nil, guarded)
        begin
          get(stream, version: version, connection: streams, session: session, authorization: authorization)
        rescue error : CrystalLLM::Transport::HTTPError
          response = error.response
          if response.status == 404 && session
            raise SessionExpired.new("#{@url.host} ended the session", session: subscription)
          end
          if response.status == 405
            raise Error.new("#{@url.host} sends no events", code: Client::METHOD_NOT_FOUND)
          end

          raise failure(response, stream)
        rescue error : IO::Error | OpenSSL::Error
          raise unanswered(error, stream)
        end
      end

      private def current_subscription?(subscription : SessionKey?) : Bool
        current = session_key
        current.nil? ? subscription.nil? : current.same?(subscription)
      end

      private def get(stream : Stream, *, version : String?, authorization : OAuth::Authorization?, session : String?,
                      timeout : Float64? = nil, last_event_id : String? = nil,
                      connection : CrystalLLM::Transport::Connection::Client = @connection) : Stream
        read(stream) do
          connection.get(@url) do |request|
            request.headers["Accept"] = "text/event-stream"
            request.headers["MCP-Protocol-Version"] = version if version
            request.headers["Mcp-Session-Id"] = session if session
            request.headers["Last-Event-ID"] = last_event_id if last_event_id
            custom_headers("GET", authorization).each { |name, value| request.headers[name] = value }
            reading(stream, request)
            stream.attach(request, timeout, default: @timeout)
          end
        end
        responded(stream.headers)
        stream
      rescue error : CrystalLLM::Transport::HTTPError
        responded(error.response.headers)
        raise error
      end

      private def streams : CrystalLLM::Transport::Connection::Client
        @streams ||= connect(LISTEN_TIMEOUT)
      end

      private def receiver(version : String?, on_notification : Proc(Message, Nil)?,
                           authorization : OAuth::Authorization?, session : String?) : Proc(Message, Nil)
        ->(message : Message) do
          if message.has_key?("id")
            answer(message, version: version, authorization: authorization, session: session)
          else
            on_notification.try(&.call(message))
          end
          nil
        end
      end

      private def answer(request : Message, *, version : String?, authorization : OAuth::Authorization?,
                         session : String?) : Nil
        post(Client.reply(request), version: version, connection: answers, authorization: authorization, session: session)
        nil
      rescue error : CrystalLLM::Error
        CrystalLLM.logger.debug do
          "#{@url.host} did not take the answer to #{request["method"]?.try(&.as_s?)}: #{error.message}"
        end
      end

      private def answers : CrystalLLM::Transport::Connection::Client
        @answers ||= connect
      end

      private def resend?(stream : Stream, message : Message) : Bool
        return false unless stream.interrupted?
        return true unless Support::JSONValue.string?(message["method"]?) == "tools/call"

        name = Support::JSONValue.string?(Support::JSONValue.dig?(message, "params", "name"))
        @idempotent.try(&.call(name)) || false
      end

      private def resumable?(stream : Stream, limit : Float64?) : Bool
        return false unless stream.interrupted? && stream.last_event_id

        limit.nil? || (stream.retry_after || 0.0) <= limit
      end

      private def wait(seconds : Float64) : Nil
        deadline = Time.instant + seconds.seconds
        loop do
          Support::Cancellation.check
          remaining = deadline - Time.instant
          break unless remaining.positive?

          sleep({remaining, CHECK_INTERVAL.seconds}.min)
        end
      end

      private def remember(stream : Stream, authorization : OAuth::Authorization?, initialized : Message?) : Nil
        result = stream.answer.try(&.["result"]?) || return
        server = result.as_h?
        id = stream.headers["mcp-session-id"]?
        if server && Client::LEGACY_VERSIONS.includes?(Support::JSONValue.string?(server["protocolVersion"]?))
          candidate = ActiveSession.new(id, authorization, server, SessionKey.new)
          confirm_session(candidate, initialized) if initialized
          replace_session(candidate)
        elsif id
          # Free an allocation the client cannot use, without adopting the
          # unsupported revision or the associated session.
          delete_session(ActiveSession.new(id, authorization))
        end
      end

      # Keep the old session and its listeners live until the replacement
      # accepts the final notification. A failed handoff owns only its own
      # allocation.
      private def confirm_session(candidate : ActiveSession, initialized : Message) : Nil
        post(initialized, version: candidate.version, authorization: candidate.authorization, session: candidate.id)
      rescue error : Exception
        Support::Cancellation.watch(nil) { delete_session(candidate) } if candidate.id
        raise error
      end

      # A legacy session belongs to its original account. Negotiate a fresh
      # one before sending anything with another sign-in.
      private def session_for(authorization : OAuth::Authorization?) : ActiveSession?
        active = @active_session
        return active unless active && switching?(authorization, active)

        raise SessionExpired.new("#{@url.host} needs a new session", session: active.key)
      end

      private def expired?(response : CrystalLLM::Transport::Response, message : Message, session : String?) : Bool
        !session.nil? && message.has_key?("id") && response.status == 404
      end

      # Some servers send a complete JSON-RPC result with an error status. The
      # result is the answer.
      private def answered?(stream : Stream) : Bool
        stream.answer.try(&.has_key?("result")) || false
      end

      # Returns how a rejected request recovered, such as with a new token or
      # a nonce for its proof, unless it already recovered that way.
      private def recover(response : CrystalLLM::Transport::Response, recovered : Array(String),
                          authorization : OAuth::Authorization?) : String?
        status = response.status
        return unless {401, 403}.includes?(status)

        challenge = OAuth.challenge(response.headers["www-authenticate"]?)
        @on_challenge.try(&.call(challenge))
        return unless status == 401 && authorization

        authorization.recover(challenge, nonce: response.headers["dpop-nonce"]?, recovered: recovered)
      end

      private def responded(headers : ::HTTP::Headers?) : Nil
        @oauth.try(&.remember_nonce(headers.try(&.["dpop-nonce"]?)))
      end

      private def headers(message : Message, version : String?, session : String?,
                          authorization : OAuth::Authorization?) : Hash(String, String)
        params = message["params"]?
        name = Support::JSONValue.dig?(params, "name") || Support::JSONValue.dig?(params, "uri") ||
               Support::JSONValue.dig?(params, "taskId")
        headers = {
          "Content-Type" => "application/json",
          "Accept"       => "application/json, text/event-stream",
        }
        headers["MCP-Protocol-Version"] = version if version
        headers["Mcp-Session-Id"] = session if session
        Support::JSONValue.string?(message["method"]?).try { |method| headers["Mcp-Method"] = method }
        header_value(name).try { |encoded| headers["Mcp-Name"] = encoded }
        headers.merge(custom_headers("POST", authorization, cleanup: cleanup?(message)))
      end

      private def cleanup?(message : Message) : Bool
        {"notifications/cancelled", "resources/unsubscribe"}.includes?(Support::JSONValue.string?(message["method"]?))
      end

      private def custom_headers(verb : String, authorization : OAuth::Authorization?, *,
                                 cleanup : Bool = false) : Hash(String, String)
        custom = @headers
        headers = custom.is_a?(Proc) ? custom.call(verb) : custom
        authorization ? headers.merge(authorization.headers(verb, cleanup: cleanup)) : headers
      end

      private def header_value(value : JSON::Any?) : String?
        return if value.nil? || value.raw.nil?

        header_value(value.as_s? || value.raw.to_s)
      end

      private def header_value(value : String) : String
        return value if value.empty? || (value.matches?(HEADER_SAFE) && !value.matches?(ENCODED_HEADER))

        "=?base64?#{Base64.strict_encode(value)}?="
      end

      private def failure(response : CrystalLLM::Transport::Response, stream : Stream) : CrystalLLM::Error
        case response.status
        when 401 then UnauthorizedError.new("#{@url.host} requires authorization", response: response)
        when 403 then forbidden(response)
        else
          error = stream.replies.first?.try { |reply| Support::JSONValue.hash?(reply["error"]?) } ||
                  {} of String => JSON::Any
          provider_message = Support::JSONValue.string?(error["message"]?)
          fallback = provider_message ? nil : "#{@url.host} answered HTTP #{response.status}"
          Error.new(fallback, provider_message: provider_message, provider: @url.host,
            code: Support::JSONValue.integer?(error["code"]?), data: error["data"]?, response: response)
        end
      end

      private def forbidden(response : CrystalLLM::Transport::Response) : CrystalLLM::Error
        challenges = OAuth.challenge(response.headers["WWW-Authenticate"]?).values.select(&.has_key?("error"))
        challenge = challenges.find { |candidate| candidate["error"]? == "insufficient_scope" } ||
                    challenges.first? || {} of String => String
        message = "#{@url.host} refused the request"
        code = challenge["error"]?
        provider_message = challenge["error_description"]? || code
        unless code == "insufficient_scope"
          return ForbiddenError.new(message, response: response, provider: @url.host, error_code: code,
            provider_message: provider_message)
        end

        InsufficientScopeError.new(message, scopes: challenge["scope"]?.to_s.split, response: response,
          provider: @url.host, error_code: code, provider_message: provider_message)
      end

      private def unanswered(error : Exception, stream : Stream) : Exception
        return error if stream.raised?(error)

        ConnectionError.new(error.message, provider: @url.host, cause: error)
      end

      # Collects the answers in one response and yields the messages the
      # server sends of its own, notifications and requests, as they arrive.
      # The body is either a single JSON value or a server-sent event stream;
      # the first character tells them apart. An event stream stops being
      # read once it carries the answer to request *id*, since servers may
      # keep it open, and one that breaks midway counts as ended. The stop
      # raises so the connection is closed instead of left with unread bytes.
      # Only answers are kept, so a stream that stays open does not grow. A
      # stream that resumes another starts from its last event ID and
      # reconnection time, as an event source keeps both across
      # reconnections.
      #
      # :nodoc:
      class Stream
        # :nodoc:
        class Abandoned < Exception
        end

        getter id : JSON::Any?
        getter headers : ::HTTP::Headers

        @events : Bool? = nil
        @raised : Exception? = nil
        @last_event_id : String?
        @retry_after : Float64?
        @parser : CrystalLLM::Transport::EventStreamParser
        @body : IO::Memory
        @replies : Array(Transport::Message)

        # The socket the stream is read from, when something may cancel it.
        property socket : IO? = nil

        @timeout : Float64? = nil
        @deadline : Time::Instant? = nil

        def initialize(@id : JSON::Any?, @on_message : Proc(Transport::Message, Nil)?, *, resumed : Stream? = nil)
          @last_event_id = resumed.try(&.last_event_id)
          @retry_after = resumed.try(&.retry_after)
          @parser = CrystalLLM::Transport::EventStreamParser.new
          @body = IO::Memory.new
          @replies = [] of Transport::Message
          @headers = ::HTTP::Headers.new
        end

        # *timeout* limits the wait for each JSON-RPC message, and with
        # *default* in its place, the wait for each byte.
        def attach(request : CrystalLLM::Transport::Request, timeout : Float64?, *, default : Float64) : Nil
          @timeout = timeout
          extend_deadline(now)
          request.options.timeout = timeout || default
          request.options.on_data = ->(chunk : Bytes, _size : Int64, env : CrystalLLM::Transport::Env) { feed(chunk, env) }
        end

        # A response without a body arrives with its headers alone.
        def finish(headers : ::HTTP::Headers?) : self
          @headers = headers if headers
          self
        end

        # A stream whose socket `HTTP#interrupt` closed was cancelled, not
        # broken.
        def read(& : -> CrystalLLM::Transport::Response) : self
          finish(yield.headers)
        rescue Abandoned
          self
        rescue error : IO::TimeoutError
          raise error if raised?(error) || answer.nil?

          self
        rescue error : IO::Error | OpenSSL::Error
          Support::Cancellation.check
          raise error if raised?(error) || !events?

          self
        end

        def raised?(error : Exception) : Bool
          @raised.same?(error)
        end

        def feed(chunk : Bytes, env : CrystalLLM::Transport::Env? = nil) : Nil
          Support::Cancellation.check
          env.try(&.response_headers).try { |headers| @headers = headers }
          if @events == false
            @body.write(chunk)
            return
          end

          arrived = now
          if @events.nil?
            @body.write(chunk)
            classify
            return check_unclassified_deadline(arrived) if @events.nil?

            chunk = @body.to_slice
          end
          return unless @events

          check_deadline(arrived)
          @parser.feed(chunk) { |_type, data, _id| receive_event(data, arrived) }
          abandon_if_answered
        end

        def replies : Array(Transport::Message)
          if @events == false && @body.size > 0
            text = @body.to_s
            @body = IO::Memory.new
            receive(text, now)
          end
          @replies
        end

        def answer : Transport::Message?
          replies.find { |reply| !reply.has_key?("method") && reply["id"]? == id }
        end

        def interrupted? : Bool
          events? && answer.nil?
        end

        def last_event_id : String?
          @parser.last_event_id.empty? ? @last_event_id : @parser.last_event_id
        end

        def retry_after : Float64?
          @parser.reconnection_time.try { |time| time / 1000.0 } || @retry_after
        end

        # What the wait for a message is measured with.
        private def now : Time::Instant
          Time.instant
        end

        private def events? : Bool
          events = @events
          events.nil? ? !@body.to_s.scrub.strip.empty? : events
        end

        # JSON may start with a byte order mark, which the event stream parser
        # drops itself, so the first bytes wait until they can be told apart
        # from one.
        private def classify : Nil
          bom = CrystalLLM::Transport::EventStreamParser::BOM
          body = @body.to_slice
          return if body.size <= bom.size && bom[0, body.size] == body

          marked = body.size > bom.size && body[0, bom.size] == bom
          text = String.new(marked ? body[bom.size..] : body).scrub.lstrip
          return if text.empty?

          @events = !text.starts_with?('{') && !text.starts_with?('[')
          return if @events || !marked

          rest = body[bom.size..].dup
          @body = IO::Memory.new
          @body.write(rest)
        end

        private def check_unclassified_deadline(at : Time::Instant) : Nil
          type = @headers["content-type"]?.to_s.downcase
          check_deadline(at) if type.starts_with?("text/event-stream")
        end

        private def check_deadline(at : Time::Instant) : Nil
          deadline = @deadline
          return unless deadline && at > deadline

          raise IO::TimeoutError.new("The server did not answer in time")
        end

        private def extend_deadline(from : Time::Instant) : Nil
          @timeout.try { |timeout| @deadline = from + timeout.seconds }
        end

        private def abandon_if_answered : Nil
          raise Abandoned.new if answer && !@headers.empty?
        end

        private def receive_event(data : String, arrived : Time::Instant) : Nil
          receive(data, arrived) unless data.empty?
        end

        private def receive(data : String, arrived : Time::Instant) : Nil
          parsed = begin
            JSON.parse(data.scrub)
          rescue JSON::ParseException
            CrystalLLM.logger.debug { "MCP server sent a message that is not JSON" }
            return
          end
          messages = (parsed.as_a? || [parsed]).compact_map(&.as_h?)
          extend_deadline(arrived) unless messages.empty?
          messages.each do |message|
            Support::JSONValue.truthy?(message["method"]?) ? deliver(message) : (@replies << message)
          end
        end

        private def deliver(message : Transport::Message) : Nil
          @on_message.try(&.call(message))
        rescue error : Exception
          @raised = error
          raise error
        end
      end
    end
  end
end
