# ported from spec/ruby_llm/transport/websocket_connection_spec.rb @ ruby_llm 2.3.0.
# The cases that stub Ruby's Socket.tcp to observe its timeouts are covered
# here by servers that do not answer.
#
# Not ported: "keeps waiting for a frame when a socket wait returns early
# without one" (Crystal's sockets wait inside their reads), and the failures
# made by stubbing the driver or `write` ("raises ConnectionError when a read
# fails with IOError", "... when a send fails with IOError", "... when a write
# fails", "ends a read quietly when it fails after the connection closed"),
# which a peer that drops the connection stands for.

require "../spec_helper"
require "../support/transport_helpers"
require "digest/sha1"

private alias WebsocketConnection = CrystalLLM::Transport::WebsocketConnection

private FIXTURES = File.join(__DIR__, "..", "fixtures", "transport")

# Runs a WebSocket server that echoes each message, or stays silent, and
# yields its URL and the headers of the last opening request.
private def with_server(echo : Bool = true, & : String, Array(HTTP::Headers) ->) : Nil
  seen = [] of HTTP::Headers
  handler = HTTP::WebSocketHandler.new do |socket, context|
    seen << context.request.headers
    if echo
      socket.on_message { |message| socket.send(message) }
      socket.on_binary { |message| socket.send(message) }
    end
  end
  server = HTTP::Server.new([handler])
  address = server.bind_tcp("127.0.0.1", 0)
  spawn { server.listen }
  Fiber.yield
  begin
    yield "ws://127.0.0.1:#{address.port}", seen
  ensure
    server.close
  end
end

# Runs a TCP server that hands each accepted socket to *serve*.
private def with_tcp_server(serve : TCPSocket ->, & : Int32 ->) : Nil
  server = TCPServer.new("127.0.0.1", 0)
  accepted = [] of TCPSocket
  spawn do
    while socket = server.accept?
      accepted << socket
      spawn { serve.call(socket) }
    end
  end
  begin
    yield server.local_address.port
  ensure
    accepted.each { |socket| socket.close rescue nil }
    server.close
  end
end

# Accepts the opening handshake by hand.
private def accept_handshake(socket : TCPSocket) : Nil
  request = HTTP::Request.from_io(socket).as(HTTP::Request)
  key = request.headers["Sec-WebSocket-Key"]
  accept = Base64.strict_encode(Digest::SHA1.digest("#{key}258EAFA5-E914-47DA-95CA-C5AB0DC85B11"))
  socket << "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
  socket << "Sec-WebSocket-Accept: #{accept}\r\n\r\n"
  socket.flush
end

private def frame(opcode : Int32, payload : Bytes) : Bytes
  Bytes[0x80 | opcode, payload.size] + payload
end

private def seconds_to_fail_opening(url : String, config : CrystalLLM::Configuration) : Time::Span
  started = Time.instant
  expect_raises(CrystalLLM::Error, /timed out/) do
    WebsocketConnection.open(url, headers: {} of String => String, config: config) { nil }
  end
  Time.instant - started
end

private NO_HEADERS = {} of String => String

describe CrystalLLM::Transport::WebsocketConnection do
  it "blocks accidental external connections while the specs run" do
    expect_raises(Exception, /Blocked external network request/) do
      WebsocketConnection.open("wss://example.com", headers: NO_HEADERS, config: CrystalLLM::Configuration.new) { nil }
    end
  end

  it "connects to an IPv6 address without its URL brackets" do
    server = HTTP::Server.new([HTTP::WebSocketHandler.new { |socket, _| socket.on_message { |text| socket.send(text) } }])
    address = server.bind_tcp("::1", 0)
    spawn { server.listen }
    begin
      WebsocketConnection.open("ws://[::1]:#{address.port}/", headers: NO_HEADERS,
        config: CrystalLLM::Configuration.new) do |connection|
        connection.send_text("Hello")
        connection.read.should eq("Hello")
      end
    ensure
      server.close
    end
  end

  it "performs a real WebSocket handshake and exchanges frames" do
    with_server do |url, _seen|
      WebsocketConnection.open(url, headers: NO_HEADERS, config: CrystalLLM::Configuration.new) do |connection|
        connection.url.should eq(url)
        connection.send_text("Hello Crystal")
        connection.read.should eq("Hello Crystal")
      end
    end
  end

  it "sends its headers with the opening request, leaving out those without a value" do
    with_server do |url, seen|
      headers = {"Authorization" => "Bearer key", "X-Empty" => nil}
      WebsocketConnection.open("#{url}/v1/listen?model=m", headers: headers, config: CrystalLLM::Configuration.new) do |connection|
        connection.send_text("ping")
        connection.read
      end

      seen.last["Authorization"].should eq("Bearer key")
      seen.last["X-Empty"]?.should be_nil
    end
  end

  it "closes the socket when the caller raises" do
    with_server do |url, _seen|
      opened = nil
      expect_raises(Exception, "Stopped") do
        WebsocketConnection.open(url, headers: NO_HEADERS, config: CrystalLLM::Configuration.new) do |connection|
          opened = connection
          raise "Stopped"
        end
      end

      expect_raises(CrystalLLM::Error, "WebSocket connection is closed") { opened.not_nil!.send_text("late") }
    end
  end

  it "preserves arbitrary binary frame bytes" do
    with_server do |url, _seen|
      WebsocketConnection.open(url, headers: NO_HEADERS, config: CrystalLLM::Configuration.new) do |connection|
        connection.send_binary(Bytes[0xFF, 0x00, 0x80])
        connection.read.should eq(Bytes[0xFF, 0x00, 0x80])
      end
    end
  end

  it "yields each message while a writer sends the outgoing ones" do
    with_server do |url, _seen|
      received = [] of String | Bytes
      WebsocketConnection.open(url, headers: NO_HEADERS, config: CrystalLLM::Configuration.new) do |connection|
        write = ->(socket : WebsocketConnection) do
          socket.send_text("one")
          socket.send_text("two")
          nil
        end
        connection.each_message(write: write) do |message|
          received << message
          connection.close if received.size == 2
        end
      end

      received.should eq(%w[one two])
    end
  end

  it "raises what the writer raised" do
    with_server do |url, _seen|
      expect_raises(ArgumentError, "the writer failed") do
        WebsocketConnection.open(url, headers: NO_HEADERS, config: CrystalLLM::Configuration.new) do |connection|
          write = ->(_socket : WebsocketConnection) { raise ArgumentError.new("the writer failed"); nil }
          connection.each_message(write: write) { |_message| nil }
        end
      end
    end
  end

  it "fails when the connection closes before the writer has finished" do
    with_server do |url, _seen|
      blocked = Channel(Nil).new
      expect_raises(CrystalLLM::Error, /before outgoing messages finished/) do
        WebsocketConnection.open(url, headers: NO_HEADERS, config: CrystalLLM::Configuration.new) do |connection|
          write = ->(socket : WebsocketConnection) do
            socket.send_text("Waiting for an acknowledgement")
            blocked.receive
            nil
          end
          connection.each_message(write: write) { |_message| connection.close }
        end
      end
      blocked.send(nil)
    end
  end

  it "rejects an untrusted TLS certificate" do
    context = OpenSSL::SSL::Context::Server.new
    context.certificate_chain = File.join(FIXTURES, "localhost.crt")
    context.private_key = File.join(FIXTURES, "localhost.key")
    server = HTTP::Server.new { |http| http.response.print("unreachable") }
    address = server.bind_tls("127.0.0.1", 0, context)
    spawn { server.listen }
    Fiber.yield
    begin
      expect_raises(CrystalLLM::ConnectionError, /certificate verify failed/) do
        WebsocketConnection.open("wss://127.0.0.1:#{address.port}", headers: NO_HEADERS,
          config: CrystalLLM::Configuration.new) { nil }
      end
    ensure
      server.close
    end
  end

  it "delivers messages received before a close frame that carries an error" do
    serve = ->(socket : TCPSocket) do
      accept_handshake(socket)
      socket.write(frame(1, "the last transcript".to_slice))
      socket.write(frame(8, Bytes[0x03, 0xF3] + "done".to_slice))
      socket.flush
      socket.gets_to_end rescue nil
      nil
    end
    with_tcp_server(serve) do |port|
      received = [] of String | Bytes

      expect_raises(CrystalLLM::Error, "WebSocket closed with code 1011: done") do
        WebsocketConnection.open("ws://127.0.0.1:#{port}", headers: NO_HEADERS,
          config: CrystalLLM::Configuration.new) do |connection|
          while message = connection.read(timeout: 2)
            received << message
          end
        end
      end
      received.should eq(["the last transcript"])
    end
  end

  it "delivers a queued message when answering the close frame fails" do
    serve = ->(socket : TCPSocket) do
      accept_handshake(socket)
      socket.write(frame(1, "the last transcript".to_slice))
      socket.write(frame(8, Bytes[0x03, 0xE8]))
      socket.flush
      socket.gets_to_end rescue nil
      nil
    end
    with_tcp_server(serve) do |port|
      WebsocketConnection.open("ws://127.0.0.1:#{port}", headers: NO_HEADERS,
        config: CrystalLLM::Configuration.new) do |connection|
        # Every write from here on fails with EPIPE.
        connection.@socket.as(TCPSocket).close_write
        connection.read(timeout: 1).should eq("the last transcript")
      end
    end
  end

  it "returns nil once the peer has closed normally" do
    serve = ->(socket : TCPSocket) do
      accept_handshake(socket)
      socket.write(frame(1, "bye".to_slice))
      socket.write(frame(8, Bytes[0x03, 0xE8]))
      socket.flush
      socket.gets_to_end rescue nil
      nil
    end
    with_tcp_server(serve) do |port|
      WebsocketConnection.open("ws://127.0.0.1:#{port}", headers: NO_HEADERS,
        config: CrystalLLM::Configuration.new) do |connection|
        connection.read.should eq("bye")
        connection.read.should be_nil
        connection.read.should be_nil
      end
    end
  end

  it "fails when the peer drops an open connection without a close frame" do
    serve = ->(socket : TCPSocket) do
      accept_handshake(socket)
      socket.close
      nil
    end
    with_tcp_server(serve) do |port|
      expect_raises(CrystalLLM::Error, /without a close frame/) do
        WebsocketConnection.open("ws://127.0.0.1:#{port}", headers: NO_HEADERS,
          config: CrystalLLM::Configuration.new, &.read)
      end
    end
  end

  it "fails if the peer closes before the opening handshake" do
    with_tcp_server(->(socket : TCPSocket) { socket.close; nil }) do |port|
      expect_raises(CrystalLLM::Error, /without a close frame/) do
        WebsocketConnection.open("ws://127.0.0.1:#{port}", headers: NO_HEADERS,
          config: CrystalLLM::Configuration.new) { nil }
      end
    end
  end

  it "fails when the server refuses the upgrade" do
    serve = ->(socket : TCPSocket) do
      HTTP::Request.from_io(socket)
      socket << "HTTP/1.1 401 Unauthorized\r\nContent-Length: 0\r\n\r\n"
      socket.flush
      nil
    end
    with_tcp_server(serve) do |port|
      expect_raises(CrystalLLM::UnauthorizedError) do
        WebsocketConnection.open("ws://127.0.0.1:#{port}", headers: NO_HEADERS,
          config: CrystalLLM::Configuration.new) { nil }
      end
    end
  end

  it "waits connect_timeout for the opening of the connection" do
    config = CrystalLLM::Configuration.new
    config.request_timeout = 5
    config.connect_timeout = 0.2

    with_tcp_server(->(_socket : TCPSocket) { nil }) do |port|
      seconds_to_fail_opening("wss://127.0.0.1:#{port}", config).should be < 2.seconds
    end
  end

  it "never waits past request_timeout for the opening handshake" do
    config = CrystalLLM::Configuration.new
    config.request_timeout = 1
    config.connect_timeout = 5

    with_tcp_server(->(_socket : TCPSocket) { nil }) do |port|
      seconds_to_fail_opening("ws://127.0.0.1:#{port}", config).should be < 3.seconds
    end
  end

  it "bounds a read when the peer sends no frames" do
    config = CrystalLLM::Configuration.new
    config.request_timeout = 1
    with_server(echo: false) do |url, _seen|
      WebsocketConnection.open(url, headers: NO_HEADERS, config: config) do |connection|
        expect_raises(CrystalLLM::Error, /timed out/) { connection.read }
      end
    end
  end

  it "bounds a read by the timeout it is given" do
    with_server(echo: false) do |url, _seen|
      WebsocketConnection.open(url, headers: NO_HEADERS, config: CrystalLLM::Configuration.new) do |connection|
        started = Time.instant
        expect_raises(CrystalLLM::Error, /timed out/) { connection.read(timeout: 0.2) }
        (Time.instant - started).should be < 2.seconds
      end
    end
  end

  it "ends a blocked read when another fiber closes the connection" do
    with_server(echo: false) do |url, _seen|
      WebsocketConnection.open(url, headers: NO_HEADERS, config: CrystalLLM::Configuration.new) do |connection|
        result = Channel(String | Bytes | Nil).new(1)
        spawn { result.send(connection.read) }
        Fiber.yield
        connection.close

        select
        when message = result.receive
          message.should be_nil
        when timeout(1.second)
          fail "the read did not end"
        end
      end
    end
  end

  describe "failures an HTTP request reports as CrystalLLM errors" do
    {
      400 => CrystalLLM::BadRequestError, 401 => CrystalLLM::UnauthorizedError,
      429 => CrystalLLM::RateLimitError, 503 => CrystalLLM::ServiceUnavailableError,
    }.each do |status, error_class|
      it "raises #{error_class} when the handshake answers #{status}" do
        serve = ->(socket : TCPSocket) do
          HTTP::Request.from_io(socket)
          socket << "HTTP/1.1 #{status} Refused\r\nRetry-After: 7\r\nContent-Length: 0\r\n\r\n"
          socket.flush
          nil
        end
        with_tcp_server(serve) do |port|
          error = expect_raises(CrystalLLM::Error) do
            WebsocketConnection.open("ws://127.0.0.1:#{port}", headers: NO_HEADERS,
              config: CrystalLLM::Configuration.new) { nil }
          end

          error.class.should eq(error_class)
          error.response.not_nil!.status.should eq(status)
          error.response.not_nil!.headers["Retry-After"].should eq("7")
        end
      end
    end

    it "raises ConnectionError when the connection is refused" do
      error = expect_raises(CrystalLLM::ConnectionError) do
        WebsocketConnection.open("ws://127.0.0.1:#{TransportSpec.closed_port}", headers: NO_HEADERS,
          config: CrystalLLM::Configuration.new) { nil }
      end

      error.cause.should be_a(Socket::ConnectError)
      error.timeout?.should be_false
    end

    it "tells a timeout apart" do
      config = CrystalLLM::Configuration.new
      config.request_timeout = 1
      with_server(echo: false) do |url, _seen|
        WebsocketConnection.open(url, headers: NO_HEADERS, config: config) do |connection|
          expect_raises(CrystalLLM::ConnectionError) { connection.read }.timeout?.should be_true
        end
      end
    end

    it "tells a connect timeout apart" do
      config = CrystalLLM::Configuration.new
      config.connect_timeout = 0.2
      with_tcp_server(->(_socket : TCPSocket) { nil }) do |port|
        error = expect_raises(CrystalLLM::ConnectionError) do
          WebsocketConnection.open("wss://127.0.0.1:#{port}", headers: NO_HEADERS, config: config) { nil }
        end
        error.timeout?.should be_true
      end
    end

    it "times out a read whose deadline has already passed" do
      with_server(echo: false) do |url, _seen|
        WebsocketConnection.open(url, headers: NO_HEADERS, config: CrystalLLM::Configuration.new) do |connection|
          expect_raises(CrystalLLM::ConnectionError) { connection.read(timeout: 0) }.timeout?.should be_true
        end
      end
    end

    it "raises ConnectionError when a send finds the connection dropped" do
      serve = ->(socket : TCPSocket) do
        accept_handshake(socket)
        socket.linger = 0
        socket.close
        nil
      end
      with_tcp_server(serve) do |port|
        WebsocketConnection.open("ws://127.0.0.1:#{port}", headers: NO_HEADERS,
          config: CrystalLLM::Configuration.new) do |connection|
          sleep 50.milliseconds

          expect_raises(CrystalLLM::ConnectionError) { 5.times { connection.send_text("hello") } }
          expect_raises(CrystalLLM::ConnectionError) { 5.times { connection.send_binary("hello") } }
        end
      end
    end

    it "keeps the handshake error when it fails with a successful status" do
      serve = ->(socket : TCPSocket) do
        HTTP::Request.from_io(socket)
        socket << "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
        socket << "Sec-WebSocket-Accept: wrong\r\n\r\n"
        socket.flush
        nil
      end
      with_tcp_server(serve) do |port|
        error = expect_raises(CrystalLLM::Error, /Sec-WebSocket-Accept/) do
          WebsocketConnection.open("ws://127.0.0.1:#{port}", headers: NO_HEADERS,
            config: CrystalLLM::Configuration.new) { nil }
        end
        error.response.should be_nil
      end
    end
  end

  it "refuses to send once it is closed" do
    with_server do |url, _seen|
      connection = WebsocketConnection.new(url, headers: NO_HEADERS, config: CrystalLLM::Configuration.new)
      expect_raises(CrystalLLM::Error, "WebSocket connection is closed") { connection.send_text("early") }
      connection.connect.should be(connection)
      connection.close
      connection.close

      expect_raises(CrystalLLM::Error, "WebSocket connection is closed") { connection.send_binary("late") }
      connection.read.should be_nil
    end
  end

  it "rejects a proxy it cannot speak to before opening a socket" do
    config = CrystalLLM::Configuration.new
    config.http_proxy = "socks4://localhost:1080"

    expect_raises(ArgumentError, /Unsupported proxy scheme "socks4"/) do
      WebsocketConnection.open("wss://example.com", headers: NO_HEADERS, config: config) { nil }
    end
  end

  it "connects directly whatever proxy the environment names, as ruby_llm does" do
    with_server do |url, _seen|
      proxies = %w[http_proxy https_proxy ws_proxy].to_h { |name| {name, "http://proxy.example.test:1"} }
      with_env(proxies) do
        url = url.sub("127.0.0.1", "0.0.0.0")
        WebsocketConnection.open(url, headers: NO_HEADERS, config: CrystalLLM::Configuration.new) do |connection|
          connection.send_text("hello")
          connection.read.should eq("hello")
        end
      end
    end
  end

  it "rejects configured TLS options before opening a socket" do
    config = CrystalLLM::Configuration.new
    config.ssl = {ca_file: "/certs/internal-ca.pem"}

    expect_raises(ArgumentError, /do not support TLS options/) do
      WebsocketConnection.open("wss://example.com", headers: NO_HEADERS, config: config) { nil }
    end
  end

  it "rejects unsupported URL schemes and URL credentials" do
    config = CrystalLLM::Configuration.new

    expect_raises(ArgumentError, /must use ws or wss/) do
      WebsocketConnection.new("https://example.com", headers: NO_HEADERS, config: config)
    end
    expect_raises(ArgumentError, /must not contain credentials/) do
      WebsocketConnection.new("wss://secret@example.com", headers: NO_HEADERS, config: config)
    end
    expect_raises(ArgumentError, /must not contain credentials or a fragment/) do
      WebsocketConnection.new("wss://example.com/#part", headers: NO_HEADERS, config: config)
    end
  end
end
