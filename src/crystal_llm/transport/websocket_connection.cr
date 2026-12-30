# ported from lib/ruby_llm/transport/websocket_connection.rb @ ruby_llm 2.3.0
require "base64"
require "http/web_socket"
require "openssl"
require "socket"
require "uri"
require "../support/fiber_local"

module CrystalLLM
  module Transport
    # A WebSocket connection to a provider, read one message at a time.
    #
    #     Transport::WebsocketConnection.open(url, headers: provider.headers, config: config) do |socket|
    #       socket.send_text(%({"type":"start"}))
    #       while message = socket.read
    #         ...
    #       end
    #     end
    #
    # Divergences from ruby_llm:
    # - ruby_llm drives the optional websocket-driver gem over its own
    #   socket. Here the frames are the standard library's `HTTP::WebSocket`;
    #   the socket is still opened here, so that the connect, the TLS
    #   handshake, and the opening handshake are held to the timeouts.
    # - A text message is a String and a binary message is `Bytes`.
    # - `http_proxy` is honoured, where ruby_llm raises ArgumentError for
    #   it: the connection goes through a CONNECT tunnel of an HTTP or HTTPS
    #   proxy, or through a SOCKS5 proxy, as `Proxy` describes. As in
    #   ruby_llm, which opens its own socket, the proxy variables of the
    #   environment do not apply.
    # - `MAX_FRAME_BYTES` bounds a whole message rather than a frame, and is
    #   checked once the message has arrived: `HTTP::WebSocket` has no limit
    #   of its own to set.
    # - `each_message` runs its writer in a fiber. Closing the connection
    #   fails whatever the writer sends next, but a writer blocked on
    #   something other than the socket cannot be stopped from outside.
    #
    # :nodoc:
    class WebsocketConnection
      MAX_FRAME_BYTES = 16 * 1024 * 1024

      # Reads and writes through the socket and remembers why a read failed,
      # which `HTTP::WebSocket` reports only as an abnormal closure.
      private class Wire < IO
        getter read_error : Exception? = nil

        # Whether the peer ended the stream.
        getter? ended : Bool = false

        def initialize(@io : IO)
        end

        def read(slice : Bytes) : Int32
          count = @io.read(slice)
          @ended = true if count.zero? && !slice.empty?
          count
        rescue error
          @read_error = error
          raise error
        end

        def write(slice : Bytes) : Nil
          @io.write(slice)
        end

        def flush : Nil
          @io.flush
        end

        def close : Nil
          @io.close
        rescue IO::Error | OpenSSL::Error
          nil
        end

        def closed? : Bool
          @io.closed?
        end
      end

      getter url : String

      @uri : URI
      @headers : HTTP::Headers
      @timeout : Time::Span
      @connect_timeout : Time::Span
      @proxy : Proxy?
      @socket : TCPSocket? = nil
      @wire : Wire? = nil
      @websocket : HTTP::WebSocket? = nil
      @error : Error? = nil
      @opened = false
      @closed = false

      def self.open(url : String, *, headers, config : Configuration, &)
        connection = new(url, headers: headers, config: config)
        begin
          connection.connect
          yield connection
        ensure
          connection.close
        end
      end

      def initialize(@url : String, *, headers, config : Configuration)
        @uri = URI.parse(url)
        raise ArgumentError.new("WebSocket URL must use ws or wss") unless {"ws", "wss"}.includes?(@uri.scheme)
        if @uri.user || @uri.password || @uri.fragment
          raise ArgumentError.new("WebSocket URL must not contain credentials or a fragment")
        end
        raise ArgumentError.new("WebSocket connections do not support TLS options") if config.ssl

        @headers = HTTP::Headers.new
        headers.each do |name, value|
          @headers[name] = value if value
        end
        @proxy = config.http_proxy.presence.try { |proxy| Proxy.parse(proxy) }
        @timeout = config.request_timeout.seconds
        @connect_timeout = (config.connect_timeout || config.request_timeout).seconds
        @write_lock = Mutex.new
      end

      def connect : self
        Adapter.guard_external_network!(@uri)
        @proxy.try(&.guard_external_network!)
        deadline = Time.instant + @timeout
        wire = open_socket(deadline)
        @wire = wire
        handshake(wire, deadline)
        @websocket = HTTP::WebSocket.new(HTTP::WebSocket::Protocol.new(wire, masked: true, sync_close: true))
        configure_websocket
        @opened = true
        self
      rescue error
        close
        raise_failure(error)
      end

      def send_text(text : String) : Nil
        deliver { |websocket| websocket.send(text) }
      end

      def send_binary(data : Bytes | String) : Nil
        deliver { |websocket| websocket.send(data.to_slice) }
      end

      # Returns the next message, or nil once the connection has closed
      # normally. Raises an Error when *timeout* seconds pass without one,
      # when the connection closes with an error code, or when it ends
      # without a close frame.
      def read(*, timeout : Number | Time::Span | Nil = nil) : String | Bytes | Nil
        websocket = @websocket
        return raise_unread_error unless websocket && !@closed

        wait = timeout.is_a?(Number) ? timeout.seconds : (timeout || @timeout)
        @socket.try(&.read_timeout = wait)
        message = websocket.receive?
        return check_size(message) if message

        note_read_failure unless @closed
        @closed = true
        raise_unread_error
      end

      # Yields every message until the connection closes, while *write*
      # sends the outgoing messages from a fiber of its own.
      def each_message(*, write : Proc(WebsocketConnection, Nil), & : String | Bytes ->) : Nil
        writer_error : Exception? = nil
        finished = Channel(Nil).new(1)
        snapshot = Support::FiberStorage.snapshot
        spawn do
          Support::FiberStorage.inherit(snapshot) do
            write.call(self)
          rescue failure
            writer_error = failure
            close
          end
          finished.send(nil)
        end

        begin
          while message = read
            yield message
          end
          finish_writer(finished)
        rescue error
          if failure = writer_error
            raise failure
          end
          raise error
        ensure
          close
        end
        writer_error.try { |failure| raise failure }
      end

      def close : Nil
        was_closed = @closed
        # Set first: closing wakes a read blocked in another fiber, which
        # must find the connection closed rather than broken.
        @closed = true
        begin
          websocket = @websocket
          websocket.close if websocket && @opened && !was_closed
        rescue IO::Error | OpenSSL::Error | Error
          nil
        ensure
          @wire.try(&.close)
          @socket.try { |socket| socket.close unless socket.closed? }
        end
      end

      private def deliver(& : HTTP::WebSocket ->) : Nil
        ensure_open
        websocket = @websocket.not_nil!
        @write_lock.synchronize do
          @socket.try(&.write_timeout = @timeout)
          yield websocket
        end
      rescue error : IO::Error | OpenSSL::Error
        raise_failure(error)
      end

      private def finish_writer(finished : Channel(Nil)) : Nil
        select
        when finished.receive
        when timeout(1.second)
          raise Error.new("WebSocket closed before outgoing messages finished")
        end
      end

      private def configure_websocket : Nil
        # A close frame without a status code reads as 1005 here; ruby_llm's
        # driver takes it as a normal closure (1000).
        @websocket.try &.on_close do |code, reason|
          unless code.normal_closure? || code.no_status_received? || code.abnormal_closure?
            @error ||= Error.new("WebSocket closed with code #{code.value}: #{reason}")
          end
        end
      end

      private def open_socket(deadline : Time::Instant) : Wire
        port = @uri.port || (@uri.scheme == "wss" ? 443 : 80)
        host = @uri.hostname || raise ArgumentError.new("WebSocket URL has no host")
        opened_by = {Time.instant + @connect_timeout, deadline}.min
        io, socket = connect_socket(host, port, opened_by)
        @socket = socket
        return Wire.new(io) unless @uri.scheme == "wss"

        Wire.new(secure_socket(io, socket, host, opened_by))
      end

      # Returns the stream to talk through and the TCP socket under it:
      # the same socket, or one to the proxy that tunnels to *host*.
      private def connect_socket(host : String, port : Int32, opened_by : Time::Instant) : {IO, TCPSocket}
        if proxy = @proxy
          proxy.open(host, port, tunnel: true, timeout: remaining(opened_by)) { OpenSSL::SSL::Context::Client.new }
        else
          socket = Adapter.connect_tcp(host, port, remaining(opened_by))
          {socket, socket}
        end
      rescue error : OpenTimeoutError
        time_out(error)
      end

      private def secure_socket(io : IO, socket : TCPSocket, host : String, deadline : Time::Instant) : IO
        Adapter.secure(io, socket, OpenSSL::SSL::Context::Client.new, host, remaining(deadline))
      rescue error : OpenTimeoutError
        time_out(error)
      end

      # The opening handshake: an HTTP upgrade the server must accept and
      # answer with the digest of the key it was sent.
      private def handshake(wire : Wire, deadline : Time::Instant) : Nil
        key = Base64.strict_encode(Random::Secure.random_bytes(16))
        headers = @headers.dup
        headers["Host"] = host_header
        headers["Connection"] = "Upgrade"
        headers["Upgrade"] = "websocket"
        headers["Sec-WebSocket-Version"] = HTTP::WebSocket::Protocol::VERSION
        headers["Sec-WebSocket-Key"] = key

        socket = @socket
        socket.try(&.write_timeout = remaining(deadline))
        HTTP::Request.new("GET", @uri.request_target, headers).to_io(wire)
        wire.flush
        socket.try(&.read_timeout = remaining(deadline))
        answer = HTTP::Client::Response.from_io?(wire, ignore_body: true)
        raise ConnectionError.new("WebSocket connection ended without a close frame") unless answer
        raise_refused_handshake(answer)
        unless answer.status.switching_protocols?
          raise Error.new("Error during WebSocket handshake: Unexpected response code: #{answer.status_code}")
        end
        unless answer.headers["Sec-WebSocket-Accept"]? == HTTP::WebSocket::Protocol.key_challenge(key)
          raise Error.new("Error during WebSocket handshake: Sec-WebSocket-Accept mismatch")
        end
      rescue error : IO::TimeoutError
        time_out(error)
      rescue error : IO::Error
        raise ConnectionError.new("WebSocket connection ended without a close frame", cause: error)
      end

      # A server that refuses the upgrade answers with an HTTP error, which
      # says more than a failed handshake.
      private def raise_refused_handshake(answer : HTTP::Client::Response) : Nil
        return if answer.status_code < 400

        headers = HTTP::Headers.new
        answer.headers["Retry-After"]?.try { |delay| headers["Retry-After"] = delay }
        response = Response.new(status: answer.status_code, body: "", headers: headers)
        ErrorMiddleware.parse_error(provider: nil, response: response)
      end

      private def raise_failure(error : Exception) : NoReturn
        case error
        when IO::TimeoutError          then time_out(error)
        when IO::Error, OpenSSL::Error then raise ConnectionError.new(error.message, cause: error)
        else                                raise error
        end
      end

      private def time_out(cause : IO::TimeoutError = IO::TimeoutError.new("WebSocket operation timed out")) : NoReturn
        raise ConnectionError.new("WebSocket operation timed out", cause: cause)
      end

      private def host_header : String
        port = @uri.port
        default = @uri.scheme == "wss" ? 443 : 80
        port.nil? || port == default ? @uri.host.to_s : "#{@uri.host}:#{port}"
      end

      private def remaining(deadline : Time::Instant) : Time::Span
        left = deadline - Time.instant
        time_out unless left.positive?

        left
      end

      private def check_size(message : String | Bytes) : String | Bytes
        return message if message.bytesize <= MAX_FRAME_BYTES

        error = Error.new("WebSocket message exceeds #{MAX_FRAME_BYTES} bytes")
        @error ||= error
        close
        raise error
      end

      # `HTTP::WebSocket` answers a failed read by closing. A close frame
      # has already said why; anything else is read off the wire's error.
      private def note_read_failure : Nil
        return if @error

        wire = @wire
        case failure = wire.try(&.read_error)
        when IO::TimeoutError
          @error = ConnectionError.new("WebSocket operation timed out", cause: failure)
        when Exception
          @error = ConnectionError.new("WebSocket connection ended without a close frame", cause: failure)
        else
          @error = ConnectionError.new("WebSocket connection ended without a close frame") if wire && wire.ended?
        end
      end

      private def raise_unread_error : Nil
        @error.try { |error| raise error }
        nil
      end

      private def ensure_open : Nil
        raise Error.new("WebSocket connection is closed") unless @opened && !@closed
        @error.try { |error| raise error }
      end
    end
  end
end
