# Crystal-only: HTTP, HTTPS, and SOCKS5 proxies (Transport::Proxy).

require "../spec_helper"
require "../support/transport_helpers"

# Requests and WebSockets through proxies that run on 127.0.0.1: an HTTPS
# proxy with the fixture certificate, and a SOCKS5 proxy.
private alias Connection = CrystalLLM::Transport::Connection
private alias Env = CrystalLLM::Transport::Env
private alias WebsocketConnection = CrystalLLM::Transport::WebsocketConnection

private FIXTURES    = File.join(__DIR__, "..", "fixtures", "transport")
private CERTIFICATE = File.join(FIXTURES, "localhost.crt")
private NO_HEADERS  = {} of String => String

private def server_context : OpenSSL::SSL::Context::Server
  context = OpenSSL::SSL::Context::Server.new
  context.certificate_chain = CERTIFICATE
  context.private_key = File.join(FIXTURES, "localhost.key")
  context
end

# Copies both ways until either side ends.
private def relay(client : IO, upstream : IO) : Nil
  done = Channel(Nil).new(2)
  spawn do
    pump(upstream, client)
    done.send(nil)
  end
  spawn do
    pump(client, upstream)
    done.send(nil)
  end
  done.receive
  client.close rescue nil
  upstream.close rescue nil
  done.receive
end

# Copies *from* to *to*, flushing each piece through a buffered TLS socket.
private def pump(from : IO, to : IO) : Nil
  buffer = Bytes.new(4096)
  while (count = from.read(buffer)) > 0
    to.write(buffer[0, count])
    to.flush
  end
rescue IO::Error | OpenSSL::Error
  nil
ensure
  to.close rescue nil
end

# Serves *socket* in a fiber of its own, then closes it.
private def serve_in_fiber(socket : TCPSocket, serve : TCPSocket ->) : Nil
  spawn do
    serve.call(socket)
  rescue
    nil
  ensure
    socket.close rescue nil
  end
end

# Runs a TCP server on 127.0.0.1 that hands each accepted socket to
# *serve*, and yields its port.
private def with_tcp_server(serve : TCPSocket ->, & : Int32 ->) : Nil
  server = TCPServer.new("127.0.0.1", 0)
  accepted = [] of TCPSocket
  spawn do
    while socket = server.accept?
      accepted << socket
      serve_in_fiber(socket, serve)
    end
  end
  begin
    yield server.local_address.port
  ensure
    accepted.each { |socket| socket.close rescue nil }
    server.close
  end
end

# What a proxy was asked for.
private record ProxyRequest, method : String, target : String, headers : HTTP::Headers

# An HTTPS proxy: TLS with the fixture certificate, then a CONNECT tunnel
# or a request forwarded by its full URL. With *credentials* it answers 407
# to a request without them.
private def with_https_proxy(credentials : String? = nil, & : Int32, Array(ProxyRequest) ->) : Nil
  requests = [] of ProxyRequest
  context = server_context
  serve = ->(socket : TCPSocket) { serve_https_proxy(socket, context, credentials, requests) }
  with_tcp_server(serve) { |port| yield port, requests }
end

private def serve_https_proxy(socket : TCPSocket, context : OpenSSL::SSL::Context::Server, credentials : String?,
                              requests : Array(ProxyRequest)) : Nil
  tls = OpenSSL::SSL::Socket::Server.new(socket, context, sync_close: true)
  request = HTTP::Request.from_io(tls).as(HTTP::Request)
  requests << ProxyRequest.new(request.method, request.resource, request.headers)
  if credentials && request.headers["Proxy-Authorization"]? != "Basic #{Base64.strict_encode(credentials)}"
    tls << "HTTP/1.1 407 Proxy Authentication Required\r\nContent-Length: 0\r\n\r\n"
    tls.flush
    tls.close
    return
  end

  if request.method == "CONNECT"
    host, _, port = request.resource.rpartition(':')
    upstream = TCPSocket.new(host, port.to_i)
    tls << "HTTP/1.1 200 Connection established\r\n\r\n"
    tls.flush
  else
    url = URI.parse(request.resource)
    upstream = TCPSocket.new(url.hostname.not_nil!, url.port || 80)
    headers = request.headers.dup
    headers.delete("Proxy-Authorization")
    HTTP::Request.new(request.method, url.request_target, headers).to_io(upstream)
    upstream.flush
  end
  relay(tls, upstream)
end

# What a SOCKS5 proxy was asked for.
private record SocksRequest, methods : Bytes, type : UInt8, host : String, port : Int32

# A SOCKS5 proxy. With *credentials* it requires username/password
# authentication; with *refuse* it answers every request with "connection
# refused".
private def with_socks_proxy(credentials : {String, String}? = nil, refuse : Bool = false,
                             & : Int32, Array(SocksRequest) ->) : Nil
  requests = [] of SocksRequest
  serve = ->(socket : TCPSocket) { serve_socks_proxy(socket, credentials, refuse, requests) }
  with_tcp_server(serve) { |port| yield port, requests }
end

private def serve_socks_proxy(socket : TCPSocket, credentials : {String, String}?, refuse : Bool,
                              requests : Array(SocksRequest)) : Nil
  greeting = Bytes.new(2)
  socket.read_fully(greeting)
  methods = Bytes.new(greeting[1])
  socket.read_fully(methods)
  method = credentials ? 0x02_u8 : 0x00_u8
  unless methods.includes?(method)
    socket.write(Bytes[5, 0xFF])
    return
  end
  socket.write(Bytes[5, method])

  if credentials
    version = socket.read_byte
    user = socket.read_string(socket.read_byte.not_nil!.to_i)
    password = socket.read_string(socket.read_byte.not_nil!.to_i)
    if version != 1 || {user, password} != credentials
      socket.write(Bytes[1, 1])
      return
    end
    socket.write(Bytes[1, 0])
  end

  head = Bytes.new(4)
  socket.read_fully(head)
  host = case head[3]
         when 1
           address = Bytes.new(4)
           socket.read_fully(address)
           address.join('.')
         when 4
           address = Bytes.new(16)
           socket.read_fully(address)
           groups = (0...8).map { |index| IO::ByteFormat::BigEndian.decode(UInt16, address[index * 2, 2]).to_s(16) }
           Socket::IPAddress.new(groups.join(':'), 0).address
         else
           socket.read_string(socket.read_byte.not_nil!.to_i)
         end
  port = socket.read_bytes(UInt16, IO::ByteFormat::BigEndian).to_i
  requests << SocksRequest.new(methods, head[3], host, port)

  upstream = begin
    TCPSocket.new(host, port) unless refuse
  rescue Socket::Error
    nil
  end
  unless upstream
    socket.write(Bytes[5, 5, 0, 1, 0, 0, 0, 0, 0, 0])
    return
  end
  socket.write(Bytes[5, 0, 0, 1, 127, 0, 0, 1, 0, 0])
  relay(socket, upstream)
end

# Runs a TLS server with the fixture certificate and yields its port.
private def with_tls_server(& : Int32 ->) : Nil
  server = HTTP::Server.new { |http| TransportSpec.json(http, 200, %({"secure":true})) }
  address = server.bind_tls("127.0.0.1", 0, server_context)
  spawn { server.listen }
  Fiber.yield
  begin
    yield address.port
  ensure
    server.close
  end
end

# Runs a WebSocket server that echoes each message, over TLS with *tls*,
# and yields its port.
private def with_websocket_server(tls : Bool = false, & : Int32 ->) : Nil
  handler = HTTP::WebSocketHandler.new do |socket, _context|
    socket.on_message { |message| socket.send("echo: #{message}") }
  end
  server = HTTP::Server.new([handler])
  address = tls ? server.bind_tls("127.0.0.1", 0, server_context) : server.bind_tcp("127.0.0.1", 0)
  spawn { server.listen }
  Fiber.yield
  begin
    yield address.port
  ensure
    server.close
  end
end

# Makes the fixture certificate the default trust store while the block
# runs, for the connections that take no TLS options.
private def trusting_fixture_certificate(&) : Nil
  previous = ENV["SSL_CERT_FILE"]?
  ENV["SSL_CERT_FILE"] = CERTIFICATE
  begin
    yield
  ensure
    previous ? (ENV["SSL_CERT_FILE"] = previous) : ENV.delete("SSL_CERT_FILE")
  end
end

private def proxied_config(proxy : String, api_base : String) : CrystalLLM::Configuration
  config = TransportSpec.config(api_base)
  config.http_proxy = proxy
  config.max_retries = 0
  config.ssl = {ca_file: CERTIFICATE}
  config
end

private def get(config : CrystalLLM::Configuration, path : String = "models") : CrystalLLM::Transport::Response
  Connection.new(SpecTransportProvider.new(config), config).get(path)
end

private def echo_through(proxy : String, url : String) : String | Bytes | Nil
  config = CrystalLLM::Configuration.new
  config.http_proxy = proxy
  config.request_timeout = 5
  WebsocketConnection.open(url, headers: NO_HEADERS, config: config) do |socket|
    socket.send_text("hello")
    socket.read
  end
end

private def streaming_handler
  ->(context : HTTP::Server::Context, _count : Int32) do
    context.response.content_type = "text/event-stream"
    ["data: one\n\n", "data: two\n\n"].each do |event|
      context.response.print(event)
      context.response.flush
    end
  end
end

private def stream_through(config : CrystalLLM::Configuration) : Array(String)
  chunks = [] of String
  Connection.new(SpecTransportProvider.new(config), config).post("chat", JSON.parse("{}"), stream: true) do |request|
    request.options.on_data = ->(chunk : Bytes, _received : Int64, _env : Env) { chunks << String.new(chunk); nil }
  end
  chunks
end

describe CrystalLLM::Transport::Proxy do
  describe ".parse" do
    it "reads the scheme, host, port, and percent-decoded credentials" do
      proxy = CrystalLLM::Transport::Proxy.parse("socks5h://us%3Aer:p%40ss@[::1]:9050")

      proxy.scheme.should eq("socks5h")
      proxy.host.should eq("::1")
      proxy.port.should eq(9050)
      proxy.to_s.should eq("socks5h://[::1]:9050")
      proxy.inspect.should_not contain("p@ss")
      CrystalLLM::Transport::Proxy.parse("https://user:p%40ss@proxy.test").authorization
        .should eq("Basic #{Base64.strict_encode("user:p@ss")}")
    end

    it "defaults the port by scheme and the scheme to http" do
      CrystalLLM::Transport::Proxy.parse("https://proxy.test").port.should eq(443)
      CrystalLLM::Transport::Proxy.parse("socks5://proxy.test").port.should eq(1080)
      CrystalLLM::Transport::Proxy.parse("proxy.test:3128").scheme.should eq("http")
    end

    it "refuses a scheme it cannot speak" do
      expect_raises(ArgumentError, /Unsupported proxy scheme "socks4"/) do
        CrystalLLM::Transport::Proxy.parse("socks4://127.0.0.1:1080")
      end
    end
  end

  describe "an HTTPS proxy" do
    it "forwards a plain request by its full URL, with the proxy credentials, over TLS" do
      TransportSpec.with_server(->(context : HTTP::Server::Context, _count : Int32) {
        TransportSpec.json(context, 200, %({"via":"https"}))
      }) do |base, upstream|
        with_https_proxy("user:p@ss") do |port, requests|
          config = proxied_config("https://user:p%40ss@localhost:#{port}", "#{base}/v1")

          get(config).body["via"].should eq("https")
          requests.first.method.should eq("GET")
          requests.first.target.should eq("#{base}/v1/models")
          upstream.first.resource.should eq("/v1/models")
        end
      end
    end

    it "tunnels to a TLS destination with CONNECT" do
      with_tls_server do |destination|
        with_https_proxy("user:secret") do |port, requests|
          config = proxied_config("https://user:secret@localhost:#{port}", "https://localhost:#{destination}/v1")

          get(config).body["secure"].should eq(true)
          requests.first.method.should eq("CONNECT")
          requests.first.target.should eq("localhost:#{destination}")
          requests.first.headers["Proxy-Authorization"].should eq("Basic #{Base64.strict_encode("user:secret")}")
        end
      end
    end

    it "raises a ConnectionError when the proxy refuses the credentials" do
      with_tls_server do |destination|
        with_https_proxy("user:secret") do |port, _requests|
          config = proxied_config("https://user:wrong@localhost:#{port}", "https://localhost:#{destination}/v1")

          error = expect_raises(CrystalLLM::ConnectionError, /Proxy refused the tunnel to localhost:#{destination} with status 407/) do
            get(config)
          end
          error.message.to_s.should_not contain("wrong")
        end
      end
    end

    it "verifies the proxy's certificate with the TLS options" do
      with_https_proxy do |port, requests|
        config = proxied_config("https://localhost:#{port}", "http://127.0.0.1:9/v1")
        config.ssl = nil

        expect_raises(CrystalLLM::ConnectionError, /certificate verify failed/) { get(config) }
        requests.should be_empty
      end
    end

    it "streams a response through the proxy" do
      TransportSpec.with_server(streaming_handler) do |base, _upstream|
        with_https_proxy do |port, _requests|
          stream_through(proxied_config("https://localhost:#{port}", "#{base}/v1")).join
            .should eq("data: one\n\ndata: two\n\n")
        end
      end
    end

    it "carries a WebSocket through a CONNECT tunnel" do
      trusting_fixture_certificate do
        with_websocket_server(tls: true) do |destination|
          with_https_proxy("user:secret") do |port, requests|
            echo_through("https://user:secret@localhost:#{port}", "wss://localhost:#{destination}/socket")
              .should eq("echo: hello")
            requests.first.method.should eq("CONNECT")
          end
        end
      end
    end
  end

  describe "a SOCKS5 proxy" do
    it "sends a request through the proxy, resolving the name locally" do
      TransportSpec.with_server(->(context : HTTP::Server::Context, _count : Int32) {
        TransportSpec.json(context, 200, %({"via":"socks"}))
      }) do |base, upstream|
        with_socks_proxy do |port, requests|
          destination = URI.parse(base).port
          config = proxied_config("socks5://127.0.0.1:#{port}", "http://localhost:#{destination}/v1")

          get(config).body["via"].should eq("socks")
          requests.first.methods.should eq(Bytes[0])
          requests.first.type.should eq(1)
          requests.first.host.should eq("127.0.0.1")
          requests.first.port.should eq(destination)
          upstream.first.resource.should eq("/v1/models")
          upstream.first.headers["Host"].should eq("localhost:#{destination}")
        end
      end
    end

    it "hands the name to a socks5h proxy and authenticates with the credentials" do
      with_tls_server do |destination|
        with_socks_proxy({"us:er", "p@ss"}) do |port, requests|
          config = proxied_config("socks5h://us%3Aer:p%40ss@127.0.0.1:#{port}", "https://localhost:#{destination}/v1")

          get(config).body["secure"].should eq(true)
          requests.first.methods.should eq(Bytes[0, 2])
          requests.first.type.should eq(3)
          requests.first.host.should eq("localhost")
        end
      end
    end

    it "raises a ConnectionError when the proxy rejects the credentials" do
      with_socks_proxy({"user", "secret"}) do |port, requests|
        config = proxied_config("socks5://user:wrong@127.0.0.1:#{port}", "http://127.0.0.1:9/v1")

        error = expect_raises(CrystalLLM::ConnectionError, /SOCKS5 proxy rejected the credentials/) { get(config) }
        error.message.to_s.should_not contain("wrong")
        requests.should be_empty
      end
    end

    it "raises a ConnectionError when the proxy wants credentials it was not given" do
      with_socks_proxy({"user", "secret"}) do |port, _requests|
        config = proxied_config("socks5://127.0.0.1:#{port}", "http://127.0.0.1:9/v1")

        expect_raises(CrystalLLM::ConnectionError, /accepted none of the offered authentication methods/) { get(config) }
      end
    end

    it "sends an IPv6 address as one, and maps a refused connection to a ConnectionError" do
      with_socks_proxy(refuse: true) do |port, requests|
        config = proxied_config("socks5://127.0.0.1:#{port}", "http://[::1]:8443/v1")

        expect_raises(CrystalLLM::ConnectionError, /SOCKS5 proxy could not connect to \[::1\]:8443: connection refused/) do
          get(config)
        end
        requests.first.type.should eq(4)
        requests.first.host.should eq("::1")
        requests.first.port.should eq(8443)
      end
    end

    it "raises a ConnectionError when the proxy cannot be reached" do
      config = proxied_config("socks5://127.0.0.1:#{TransportSpec.closed_port}", "http://127.0.0.1:9/v1")

      expect_raises(CrystalLLM::ConnectionError) { get(config) }
    end

    it "times out a proxy that never answers the greeting" do
      silent = ->(socket : TCPSocket) { socket.read_byte; sleep 5.seconds; nil }
      with_tcp_server(silent) do |port|
        config = proxied_config("socks5://127.0.0.1:#{port}", "http://127.0.0.1:9/v1")
        config.connect_timeout = 0.2

        started = Time.instant
        error = expect_raises(CrystalLLM::ConnectionError) { get(config) }
        error.cause.should be_a(CrystalLLM::Transport::OpenTimeoutError)
        (Time.instant - started).should be < 2.seconds
      end
    end

    it "streams a response through the proxy" do
      TransportSpec.with_server(streaming_handler) do |base, _upstream|
        with_socks_proxy do |port, _requests|
          stream_through(proxied_config("socks5h://127.0.0.1:#{port}", "#{base}/v1")).join
            .should eq("data: one\n\ndata: two\n\n")
        end
      end
    end

    it "carries a plain and a TLS WebSocket" do
      trusting_fixture_certificate do
        with_websocket_server do |plain|
          with_websocket_server(tls: true) do |secure|
            with_socks_proxy({"user", "secret"}) do |port, requests|
              echo_through("socks5h://user:secret@127.0.0.1:#{port}", "ws://127.0.0.1:#{plain}/socket")
                .should eq("echo: hello")
              echo_through("socks5h://user:secret@127.0.0.1:#{port}", "wss://localhost:#{secure}/socket")
                .should eq("echo: hello")
              requests.map(&.host).should eq(["127.0.0.1", "localhost"])
            end
          end
        end
      end
    end
  end

  describe "the external network safeguard" do
    it "refuses a proxy that is not local while the specs run" do
      config = proxied_config("socks5://proxy.example.com:1080", "http://127.0.0.1:9/v1")

      expect_raises(Exception, /Blocked external network request to proxy.example.com/) { get(config) }
      expect_raises(Exception, /Blocked external network request to proxy.example.com/) do
        echo_through("https://proxy.example.com", "ws://127.0.0.1:9/socket")
      end
    end
  end
end
