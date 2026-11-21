# ported from lib/ruby_llm/mcp/http.rb @ ruby_llm 2.2.3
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
    # callbacks it runs can make requests of their own. Older servers send
    # changes on the session's event stream instead.
    #
    # A server's own requests, on any stream, are answered right away on
    # another connection: pings with a result, the rest with method not
    # found, so a server never waits on CrystalLLM.
    #
    # Divergence: Faraday's errors are the transport's own. A failed status is
    # a `CrystalLLM::Transport::HTTPError`, a connection that failed an `IO::Error` or an
    # `OpenSSL::Error`, and a timeout an `IO::TimeoutError`.
    #
    # :nodoc:
    class HTTP < Transport
      LOOPBACK_HOSTS  = %w[localhost 127.0.0.1 ::1]
      HEADER_SAFE     = /\A[\x21-\x7E](?:[\x20-\x7E]*[\x21-\x7E])?\z/
      ENCODED_HEADER  = /\A=\?base64\?.*\?=\z/
      CLOSE_TIMEOUT   =   5
      RECONNECTS      =   3
      RECONNECT_DELAY = 1.0
      CHECK_INTERVAL  = 0.1
      URI_CHARACTERS  = /\A[A-Za-z0-9\-._~:\/?#\[\]@!$&'()*+,;=%]*\z/

      # The custom headers of a request, or what returns them for an HTTP
      # verb.
      alias Headers = Hash(String, String) | Proc(String, Hash(String, String))

      # Answers a rejected request: given its headers, its status, and the
      # ways it recovered before, returns how to send it again, or nil.
      alias Unauthorized = Proc(::HTTP::Headers, Int32, Array(String), String?)

      # Hears the headers of every response.
      alias Responded = Proc(::HTTP::Headers, Nil)

      # Answers whether the tool of a name may run again with the same
      # arguments.
      alias Idempotent = Proc(String?, Bool)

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

      def self.loopback?(url : String | URI) : Bool
        LOOPBACK_HOSTS.includes?(parse(url).hostname)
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
      getter session : String?

      @url : URI
      @headers : Headers
      @unauthorized : Unauthorized?
      @responded : Responded?
      @idempotent : Idempotent?
      @config : Configuration
      @timeout : Float64
      @connection : CrystalLLM::Transport::Connection::Client
      @listening : Array(IO)
      @listening_lock : Mutex
      @version : String?
      @streams : CrystalLLM::Transport::Connection::Client?
      @answers : CrystalLLM::Transport::Connection::Client?

      def initialize(url : String | URI, *, allow_http : Bool = false, headers : Headers = {} of String => String,
                     timeout : Float64? = nil, unauthorized : Unauthorized? = nil, responded : Responded? = nil,
                     idempotent : Idempotent? = nil, config : Configuration = CrystalLLM.config)
        @url = HTTP.parse(url)
        check_url(allow_http)

        @headers = headers
        @unauthorized = unauthorized
        @responded = responded
        @idempotent = idempotent
        @config = config
        @timeout = (timeout || config.request_timeout).to_f64
        @session = nil
        @version = nil
        @connection = connect
        @listening = [] of IO
        @listening_lock = Mutex.new
      end

      def request(message : Message, *, version : String?, timeout : Float64? = nil,
                  headers : Hash(String, String) = {} of String => String, &on_notification : Message ->) : Message
        stream = post(message, version: version, timeout: timeout, params: headers, on_notification: on_notification)
        RECONNECTS.times do
          if version == Client::VERSION
            break unless resend?(stream, message)

            fresh = message.merge({"id" => JSON::Any.new(UUID.random.to_s)})
            stream = post(fresh, version: version, timeout: timeout, params: headers, on_notification: on_notification)
          else
            break unless resumable?(stream, timeout || @timeout)

            stream = resume(stream, version: version, timeout: timeout, on_notification: on_notification)
          end
        end
        stream.answer || raise Error.new("#{@url.host} did not answer #{message["method"]?.try(&.as_s?)}")
      end

      def notify(message : Message, *, version : String?) : Nil
        post(message, version: version)
        nil
      end

      def cancel(notification : Message, *, version : String?) : Nil
        notify(notification, version: version) unless version == Client::VERSION
      end

      def listen(message : Message?, *, version : String?, &on_message : Message ->) : Message?
        return listen_to_session(version: version, on_notification: on_message) unless message

        stream = post(message, version: version, connection: streams, on_notification: on_message, listening: true)
        stream.answer || raise Error.new("#{@url.host} closed the subscription")
      end

      def close : Nil
        session = @session
        @session = nil
        return unless session

        version = @version
        response = @connection.delete(@url) do |request|
          request.headers["MCP-Protocol-Version"] = version if version
          request.headers["Mcp-Session-Id"] = session
          custom_headers("DELETE").each { |name, value| request.headers[name] = value }
          request.options.timeout = CLOSE_TIMEOUT
        end
        responded(response.headers)
      rescue error : CrystalLLM::Transport::HTTPError
        responded(error.response.headers)
      rescue IO::Error | OpenSSL::Error
        nil
      end

      # Closes the streams `listen` keeps open, which ends them: the Crystal
      # form of the CancelledError ruby_llm raises in a listener's thread.
      def interrupt : Nil
        sockets = @listening_lock.synchronize { @listening.dup }
        sockets.each do |socket|
          socket.close
        rescue IO::Error
          nil
        end
      end

      # Keeps the socket of a stream `listen` opens until the stream ends.
      private def listening(stream : Stream, listening : Bool, & : -> T) : T forall T
        return yield unless listening

        stream.on_open = ->(socket : IO) { @listening_lock.synchronize { @listening << socket }; nil }
        begin
          yield
        ensure
          stream.socket.try { |socket| @listening_lock.synchronize { @listening.delete(socket) } }
        end
      end

      private def connect : CrystalLLM::Transport::Connection::Client
        CrystalLLM::Transport::Connection.basic(@config)
      end

      private def check_url(allow_http : Bool) : Nil
        raise ArgumentError.new("MCP server URLs cannot carry credentials") if @url.user || @url.password
        return if HTTP.secure?(@url) || (allow_http && @url.scheme == "http")

        raise ArgumentError.new("MCP servers must use HTTPS, or plain HTTP on a loopback address. " \
                                "For a server on a network you trust, pass allow_http: true with the url")
      end

      private def post(message : Message, *, version : String?, timeout : Float64? = nil,
                       params : Hash(String, String) = {} of String => String, connection : CrystalLLM::Transport::Connection::Client? = nil,
                       recovered : Array(String) = [] of String, on_notification : Proc(Message, Nil)? = nil,
                       listening : Bool = false) : Stream
        connection ||= @connection
        method = Support::JSONValue.string?(message["method"]?)
        session = method == "initialize" ? nil : @session
        stream = Stream.new(message["id"]?, receiver(version, on_notification))
        begin
          listening(stream, listening) do
            stream.read do
              connection.post(@url) do |request|
                headers(message, version, session).each { |name, value| request.headers[name] = value }
                params.each { |name, value| header_value(value).try { |encoded| request.headers["Mcp-Param-#{name}"] = encoded } }
                request.body = message.to_json
                stream.attach(request, timeout || @timeout)
              end
            end
          end
          responded(stream.headers)
          remember(message, version, stream.headers)
          stream
        rescue error : CrystalLLM::Transport::HTTPError
          response = error.response
          responded(response.headers)
          return stream if answered?(stream)
          if expired?(response, message, session)
            raise SessionExpired.new("#{@url.host} ended the session", session: session)
          end

          if recovery = recover(response, recovered)
            return post(message, version: version, timeout: timeout, params: params, connection: connection,
              recovered: recovered + [recovery], on_notification: on_notification, listening: listening)
          end

          raise failure(response, stream)
        rescue error : IO::Error | OpenSSL::Error
          raise unanswered(error, stream)
        end
      end

      private def resume(stream : Stream, *, version : String?, timeout : Float64?,
                         on_notification : Proc(Message, Nil)?) : Stream
        wait(stream.retry_after || RECONNECT_DELAY)
        resumed = Stream.new(stream.id, receiver(version, on_notification), resumed: stream)
        begin
          get(resumed, version: version, timeout: timeout, last_event_id: stream.last_event_id)
        rescue CrystalLLM::Transport::HTTPError | IO::Error | OpenSSL::Error
          resumed
        end
      end

      private def listen_to_session(*, version : String?, on_notification : Proc(Message, Nil)?) : Message?
        session = @session
        stream = Stream.new(nil, receiver(version, on_notification))
        get(stream, version: version, connection: streams, session: session, listening: true)
        nil
      rescue error : CrystalLLM::Transport::HTTPError
        response = error.response
        if response.status == 404 && session
          raise SessionExpired.new("#{@url.host} ended the session", session: session)
        end
        if response.status == 405
          raise Error.new("#{@url.host} sends no events", code: Client::METHOD_NOT_FOUND)
        end

        raise failure(response, stream || Stream.new(nil, nil))
      rescue error : IO::Error | OpenSSL::Error
        raise unanswered(error, stream || Stream.new(nil, nil))
      end

      private def get(stream : Stream, *, version : String?, timeout : Float64? = nil, last_event_id : String? = nil,
                      connection : CrystalLLM::Transport::Connection::Client? = nil, session : String? = @session,
                      listening : Bool = false) : Stream
        connection ||= @connection
        listening(stream, listening) do
          stream.read do
            connection.get(@url) do |request|
              request.headers["Accept"] = "text/event-stream"
              request.headers["MCP-Protocol-Version"] = version if version
              request.headers["Mcp-Session-Id"] = session if session
              request.headers["Last-Event-ID"] = last_event_id if last_event_id
              custom_headers("GET").each { |name, value| request.headers[name] = value }
              stream.attach(request, timeout || @timeout)
            end
          end
        end
        responded(stream.headers)
        stream
      rescue error : CrystalLLM::Transport::HTTPError
        responded(error.response.headers)
        raise error
      end

      private def streams : CrystalLLM::Transport::Connection::Client
        @streams ||= connect
      end

      private def receiver(version : String?, on_notification : Proc(Message, Nil)?) : Proc(Message, Nil)
        ->(message : Message) do
          if message.has_key?("id")
            answer(message, version: version)
          else
            on_notification.try(&.call(message))
          end
          nil
        end
      end

      private def answer(request : Message, *, version : String?) : Nil
        post(Client.reply(request), version: version, connection: answers)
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

      private def remember(message : Message, version : String?, headers : ::HTTP::Headers) : Nil
        @version = version if version
        @session = headers["mcp-session-id"]? if Support::JSONValue.string?(message["method"]?) == "initialize"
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
      private def recover(response : CrystalLLM::Transport::Response, recovered : Array(String)) : String?
        status = response.status
        unauthorized = @unauthorized
        return unless unauthorized && {401, 403}.includes?(status)

        recovery = unauthorized.call(response.headers, status, recovered)
        recovery if status == 401
      end

      private def responded(headers : ::HTTP::Headers?) : Nil
        @responded.try(&.call(headers || ::HTTP::Headers.new))
      end

      private def headers(message : Message, version : String?, session : String?) : Hash(String, String)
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
        headers.merge(custom_headers("POST"))
      end

      private def custom_headers(verb : String) : Hash(String, String)
        headers = @headers
        headers.is_a?(Proc) ? headers.call(verb) : headers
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

        # The socket the stream is read from, once it is open.
        getter socket : IO? = nil

        # Hears the socket open.
        setter on_open : Proc(IO, Nil)? = nil

        def initialize(@id : JSON::Any?, @on_message : Proc(Transport::Message, Nil)?, *, resumed : Stream? = nil)
          @last_event_id = resumed.try(&.last_event_id)
          @retry_after = resumed.try(&.retry_after)
          @parser = CrystalLLM::Transport::EventStreamParser.new
          @body = IO::Memory.new
          @replies = [] of Transport::Message
          @headers = ::HTTP::Headers.new
        end

        def attach(request : CrystalLLM::Transport::Request, timeout : Float64?) : Nil
          request.options.timeout = timeout if timeout
          request.options.on_data = ->(chunk : Bytes, _size : Int64, env : CrystalLLM::Transport::Env) { feed(chunk, env) }
          request.options.on_open = ->(socket : IO) do
            @socket = socket
            @on_open.try(&.call(socket))
            nil
          end
        end

        def read(& : -> CrystalLLM::Transport::Response) : self
          response = yield
          @headers = response.headers if @headers.empty?
          self
        rescue Abandoned
          self
        rescue error : IO::TimeoutError
          raise error if raised?(error) || answer.nil?

          self
        rescue error : IO::Error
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

          if @events.nil?
            @body.write(chunk)
            text = @body.to_s
            return if text.strip.empty?

            @events = !text.lstrip.starts_with?('{') && !text.lstrip.starts_with?('[')
            chunk = @body.to_slice
          end
          return unless @events

          @parser.feed(chunk) { |_type, data, _id| receive_event(data) }
          abandon_if_answered
        end

        def replies : Array(Transport::Message)
          if @events == false && @body.size > 0
            text = @body.to_s
            @body = IO::Memory.new
            receive(text)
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

        private def events? : Bool
          @events == true
        end

        private def abandon_if_answered : Nil
          raise Abandoned.new if answer && !@headers.empty?
        end

        private def receive_event(data : String) : Nil
          receive(data) unless data.empty?
        end

        private def receive(data : String) : Nil
          parsed = JSON.parse(data)
          list = parsed.as_a? || [parsed]
          list.each do |reply|
            hash = reply.as_h? || next
            hash["method"]?.try(&.raw) ? deliver(hash) : (@replies << hash)
          end
        rescue JSON::ParseException
          CrystalLLM.logger.debug { "MCP server sent a message that is not JSON" }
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
