# Crystal-only: what Transport::Connection sends and returns, against local servers.

require "../spec_helper"
require "../support/transport_helpers"

# What `Transport::Connection` sends and returns, against servers on
# 127.0.0.1: URLs, headers, signing, usage, timeouts, the proxy, TLS, and the
# bare `Connection.basic` and `Connection.download`.
private alias Connection = CrystalLLM::Transport::Connection
private alias Env = CrystalLLM::Transport::Env
private alias Usage = CrystalLLM::Accounting::Usage

private FIXTURES = File.join(__DIR__, "..", "fixtures", "transport")

private def ok(body : String = "{}")
  ->(context : HTTP::Server::Context, _count : Int32) { TransportSpec.json(context, 200, body) }
end

private def connection_to(base : String, **options) : Connection
  config = TransportSpec.config("#{base}/v1")
  Connection.new(SpecTransportProvider.new(config), config, **options)
end

# Runs a TLS server with the fixture certificate and yields its port.
private def with_tls_server(& : Int32 ->) : Nil
  context = OpenSSL::SSL::Context::Server.new
  context.certificate_chain = File.join(FIXTURES, "localhost.crt")
  context.private_key = File.join(FIXTURES, "localhost.key")
  server = HTTP::Server.new { |http| TransportSpec.json(http, 200, %({"secure":true})) }
  address = server.bind_tls("127.0.0.1", 0, context)
  spawn { server.listen }
  Fiber.yield
  begin
    yield address.port
  ensure
    server.close
  end
end

# Accepts connections and never answers.
private def with_silent_server(& : Int32 ->) : Nil
  server = TCPServer.new("127.0.0.1", 0)
  accepted = [] of TCPSocket
  spawn do
    while socket = server.accept?
      accepted << socket
    end
  end
  begin
    yield server.local_address.port
  ensure
    accepted.each(&.close)
    server.close
  end
end

describe CrystalLLM::Transport::Connection do
  describe "URLs" do
    it "resolves a relative path under the API base" do
      TransportSpec.with_server(ok) do |base, requests|
        connection_to(base).get("models")
        connection_to(base).get("models/gpt?limit=2")

        requests.map(&.resource).should eq(["/v1/models", "/v1/models/gpt?limit=2"])
      end
    end

    it "resolves a path with a leading slash against the host" do
      TransportSpec.with_server(ok) do |base, requests|
        connection_to(base).get("/rerank")

        requests.first.resource.should eq("/rerank")
      end
    end

    it "sends a full URL where it points" do
      TransportSpec.with_server(ok) do |base, requests|
        connection_to("http://127.0.0.1:9").get("#{base}/elsewhere/models")

        requests.first.resource.should eq("/elsewhere/models")
      end
    end

    it "adds the request's query parameters to those of the path" do
      TransportSpec.with_server(ok) do |base, requests|
        connection_to(base).get("files?purpose=batch") do |request|
          request.params["limit"] = "10"
          request.params["after id"] = "a&b"
        end

        requests.first.resource.should eq("/v1/files?purpose=batch&limit=10&after+id=a%26b")
      end
    end

    it "lets the block change the path" do
      TransportSpec.with_server(ok) do |base, requests|
        connection_to(base).get("/models") { |request| request.path = request.path.lchop('/') }

        requests.first.resource.should eq("/v1/models")
      end
    end

    it "uses the API base it was given in place of the provider's" do
      TransportSpec.with_server(ok) do |base, requests|
        connection_to("http://127.0.0.1:9", api_base: "#{base}/regional").get("models")

        requests.first.resource.should eq("/regional/models")
      end
    end
  end

  describe "headers" do
    it "sends the connection's headers and the provider's, the provider's last" do
      TransportSpec.with_server(ok) do |base, requests|
        headers = {"X-Project" => "project-a", "Authorization" => "Bearer overridden"}
        connection_to(base, headers: headers).get("models")

        requests.first.headers["X-Project"].should eq("project-a")
        requests.first.headers["Authorization"].should eq("Bearer test-key")
      end
    end

    it "lets the block add, replace, and remove headers" do
      TransportSpec.with_server(ok) do |base, requests|
        connection_to(base).post("chat/completions", JSON.parse("{}")) do |request|
          request.headers["X-Request-Id"] = "abc"
          request.headers.merge!({"anthropic-beta" => "files"})
        end
        connection_to(base).post("chat/completions", JSON.parse("{}")) do |request|
          request.headers = {"X-Only" => "this"}.merge({"Accept" => "text/plain"})
        end

        requests[0].headers["X-Request-Id"].should eq("abc")
        requests[0].headers["anthropic-beta"].should eq("files")
        requests[1].headers["X-Only"].should eq("this")
        requests[1].headers["Authorization"]?.should be_nil
      end
    end
  end

  describe "responses" do
    it "parses a JSON body and exposes the status and headers" do
      handler = ->(context : HTTP::Server::Context, _count : Int32) do
        TransportSpec.json(context, 201, %({"data":[{"id":"a"}]}), {"X-Request-Id" => "req_1"})
      end
      TransportSpec.with_server(handler) do |base, _requests|
        response = connection_to(base).post("embeddings", JSON.parse("{}"))

        response.status.should eq(201)
        response.success?.should be_true
        response.body["data"][0]["id"].should eq("a")
        response.headers["x-request-id"].should eq("req_1")
        response.response_headers.not_nil!["X-Request-Id"].should eq("req_1")
        response.env.response.status.should eq(201)
      end
    end

    it "leaves a JSON body unparsed for a raw GET" do
      TransportSpec.with_server(ok(%({"jsonl":"line"}))) do |base, _requests|
        response = connection_to(base).get("files/f/content", raw: true)

        response.body.should eq(%({"jsonl":"line"}))
        String.new(response.body_bytes).should eq(%({"jsonl":"line"}))
      end
    end

    it "returns a binary body as it was sent" do
      audio = Bytes[0xFF, 0x00, 0x80, 0xFE]
      handler = ->(context : HTTP::Server::Context, _count : Int32) do
        context.response.content_type = "audio/mpeg"
        context.response.write(audio)
      end
      TransportSpec.with_server(handler) do |base, _requests|
        connection_to(base).get("audio").body_bytes.should eq(audio)
      end
    end

    it "raises the error a successful response really means" do
      TransportSpec.with_server(ok(%({"error":{"message":"quota exhausted"}}))) do |base, _requests|
        config = TransportSpec.config("#{base}/v1")
        provider = SpecTransportProvider.new(config)
        provider.success_status = 429
        config.max_retries = 0

        expect_raises(CrystalLLM::RateLimitError, "quota exhausted") do
          Connection.new(provider, config).post("chat/completions", JSON.parse("{}"))
        end
      end
    end

    it "raises an Error for a JSON response that is not JSON" do
      TransportSpec.with_server(ok("{")) do |base, _requests|
        error = expect_raises(CrystalLLM::Error, "The response body is not valid JSON") do
          connection_to(base).get("models")
        end
        error.response.not_nil!.status.should eq(200)
      end
    end
  end

  describe "signing" do
    it "signs every attempt over the method, URL, and body it sends" do
      handler = ->(context : HTTP::Server::Context, count : Int32) do
        count == 1 ? TransportSpec.json(context, 500, "{}") : TransportSpec.json(context, 200, "{}")
      end
      TransportSpec.with_server(handler) do |base, requests|
        signed = 0
        signer = ->(env : Env) do
          signed += 1
          {"X-Signature"   => "#{signed}:#{env.method}:#{env.url.request_target}:#{env.request_body_text}",
           "Authorization" => nil.as(String?)}
        end
        connection_to(base, signer: signer).post("invoke?x=1", JSON.parse(%({"a":1})))

        requests.map(&.headers.["X-Signature"]).should eq([
          %(1:post:/v1/invoke?x=1:{"a":1}), %(2:post:/v1/invoke?x=1:{"a":1}),
        ])
        requests.map(&.headers.["Authorization"]?).should eq([nil, nil])
      end
    end
  end

  describe "usage" do
    it "records one usage entry per attempt and fails the attempts that failed" do
      CrystalLLM::Provider.register(:transport, SpecTransportProvider)
      handler = ->(context : HTTP::Server::Context, count : Int32) do
        count == 1 ? TransportSpec.json(context, 500, "{}") : TransportSpec.json(context, 200, "{}")
      end
      TransportSpec.with_server(handler) do |base, _requests|
        config = TransportSpec.config("#{base}/v1")
        provider = SpecTransportProvider.new(config)
        tracker = Usage::Tracker.new(operation: "chat", provider: provider, model: nil, config: config)

        Connection.new(provider, config).post("chat/completions", JSON.parse("{}"), usage: tracker)

        tracker.entries.map(&.status).should eq(%w[failed pending])
        tracker.entries.map(&.provider).should eq(%w[transport transport])
      end
    end

    it "records nothing without a tracker" do
      TransportSpec.with_server(ok) do |base, _requests|
        connection_to(base).post("chat/completions", JSON.parse("{}")).status.should eq(200)
      end
    end
  end

  describe "timeouts" do
    it "fails with a timeout when the response takes longer than request_timeout" do
      with_silent_server do |port|
        config = TransportSpec.config("http://127.0.0.1:#{port}/v1")
        config.request_timeout = 1
        config.max_retries = 0
        started = Time.instant

        error = expect_raises(CrystalLLM::ConnectionError) do
          Connection.new(SpecTransportProvider.new(config), config).get("models")
        end
        error.timeout?.should be_true
        error.cause.should_not be_a(CrystalLLM::Transport::OpenTimeoutError)
        (Time.instant - started).should be < 3.seconds
      end
    end

    it "lets a request shorten its own timeout" do
      with_silent_server do |port|
        config = TransportSpec.config("http://127.0.0.1:#{port}/v1")
        config.max_retries = 0
        started = Time.instant

        expect_raises(CrystalLLM::ConnectionError) do
          Connection.new(SpecTransportProvider.new(config), config).get("models") do |request|
            request.options.timeout = 0.2
          end
        end
        (Time.instant - started).should be < 3.seconds
      end
    end

    it "holds the TLS handshake to connect_timeout and reports a connection that never opened" do
      with_silent_server do |port|
        config = TransportSpec.config("https://127.0.0.1:#{port}/v1")
        config.connect_timeout = 0.2
        config.max_retries = 0
        provider = SpecTransportProvider.new(config)
        tracker = Usage::Tracker.new(operation: "chat", provider: provider, model: model_from(%({"id":"m","provider":"transport"})),
          config: config)
        started = Time.instant

        error = expect_raises(CrystalLLM::ConnectionError) do
          Connection.new(provider, config).post("chat/completions", JSON.parse("{}"), usage: tracker)
        end
        error.timeout?.should be_true
        error.cause.should be_a(CrystalLLM::Transport::OpenTimeoutError)
        (Time.instant - started).should be < 3.seconds
        # A request that was never sent was not billed.
        tracker.entries.first.tokens.input.should eq(0)
      end
    end
  end

  describe "TLS" do
    it "refuses a certificate it does not trust" do
      with_tls_server do |port|
        config = TransportSpec.config("https://127.0.0.1:#{port}/v1")
        config.max_retries = 0

        error = expect_raises(CrystalLLM::ConnectionError) do
          Connection.new(SpecTransportProvider.new(config), config).get("models")
        end
        error.cause.should be_a(OpenSSL::SSL::Error)
        error.timeout?.should be_false
      end
    end

    it "trusts the CA file it is configured with" do
      with_tls_server do |port|
        config = TransportSpec.config("https://127.0.0.1:#{port}/v1")
        config.ssl = {ca_file: File.join(FIXTURES, "localhost.crt")}

        Connection.new(SpecTransportProvider.new(config), config).get("models").body["secure"].should eq(true)
      end
    end

    it "skips verification when told to" do
      with_tls_server do |port|
        config = TransportSpec.config("https://127.0.0.1:#{port}/v1")
        config.ssl = {verify: false}

        Connection.new(SpecTransportProvider.new(config), config).get("models").status.should eq(200)
      end
    end

    it "uses a ready context as given" do
      with_tls_server do |port|
        context = OpenSSL::SSL::Context::Client.new
        context.ca_certificates = File.join(FIXTURES, "localhost.crt")
        config = TransportSpec.config("https://127.0.0.1:#{port}/v1")
        config.ssl = CrystalLLM::Transport::SSLOptions.new(context: context)

        Connection.new(SpecTransportProvider.new(config), config).get("models").status.should eq(200)
        Connection.ssl_snapshot(config.ssl.not_nil!).should eq(config.ssl)
      end
    end
  end

  describe "the proxy" do
    it "sends a plain request through the proxy by its full URL, with the proxy credentials" do
      TransportSpec.with_server(ok(%({"via":"proxy"}))) do |proxy, requests|
        config = TransportSpec.config("http://upstream.invalid/v1")
        config.http_proxy = proxy.sub("http://", "http://user:p%40ss@")
        ENV.delete("CRYSTAL_LLM_BLOCK_EXTERNAL_NETWORK")
        begin
          response = Connection.new(SpecTransportProvider.new(config), config).get("models")

          response.body["via"].should eq("proxy")
          requests.first.resource.should eq("http://upstream.invalid/v1/models")
          requests.first.headers["Host"].should eq("upstream.invalid")
          requests.first.headers["Proxy-Authorization"].should eq("Basic #{Base64.strict_encode("user:p@ss")}")
        ensure
          ENV["CRYSTAL_LLM_BLOCK_EXTERNAL_NETWORK"] = "1"
        end
      end
    end

    it "asks the proxy for a tunnel to a TLS destination" do
      handler = ->(context : HTTP::Server::Context, _count : Int32) { context.response.status_code = 403 }
      TransportSpec.with_server(handler) do |proxy, requests|
        config = TransportSpec.config("https://127.0.0.1:9/v1")
        config.http_proxy = proxy
        config.max_retries = 0

        expect_raises(CrystalLLM::ConnectionError, /Proxy refused the tunnel to 127.0.0.1:9 with status 403/) do
          Connection.new(SpecTransportProvider.new(config), config).get("models")
        end
        requests.first.method.should eq("CONNECT")
        requests.first.resource.should eq("127.0.0.1:9")
      end
    end

    it "refuses a proxy it cannot speak to" do
      config = TransportSpec.config
      config.http_proxy = "socks4://127.0.0.1:1080"

      expect_raises(ArgumentError, /Unsupported proxy scheme "socks4"/) do
        Connection.new(SpecTransportProvider.new(config), config)
      end
    end
  end

  describe "the external network safeguard" do
    it "refuses a request to a host that is not local while the specs run" do
      config = TransportSpec.config("https://api.example.com/v1")

      expect_raises(Exception, /Blocked external network request to api.example.com/) do
        Connection.new(SpecTransportProvider.new(config), config).get("models")
      end
    end
  end

  describe ".basic" do
    it "sends a request with no provider headers and returns the body unparsed" do
      TransportSpec.with_server(ok(%({"plain":true}))) do |base, requests|
        response = Connection.basic.get("#{base}/token") { |request| request.headers["X-Key"] = "k" }

        response.body.should eq(%({"plain":true}))
        requests.first.headers["Authorization"]?.should be_nil
        requests.first.headers["X-Key"].should eq("k")
      end
    end

    it "encodes and parses JSON when asked to" do
      TransportSpec.with_server(ok(%({"parsed":true}))) do |base, requests|
        client = Connection.basic(TransportSpec.config) do |faraday|
          faraday.request :json
          faraday.use CrystalLLM::Transport::JsonResponse
        end
        client.url_prefix = URI.parse("#{base}/oauth")

        client.post("token", {grant_type: "client_credentials"}).body["parsed"].should eq(true)
        requests.first.resource.should eq("/oauth/token")
        requests.first.body.should eq(%({"grant_type":"client_credentials"}))
        requests.first.headers["Content-Type"].should eq("application/json")
      end
    end

    it "raises an HTTPError for a failed response, without the request" do
      handler = ->(context : HTTP::Server::Context, _count : Int32) { context.response.status_code = 404 }
      TransportSpec.with_server(handler) do |base, requests|
        error = expect_raises(CrystalLLM::Transport::HTTPError, "the server responded with status 404") do
          Connection.basic.get("#{base}/missing") { |request| request.headers["X-Key"] = "secret" }
        end
        error.response.status.should eq(404)
        error.response.env.request_headers.should be_empty
        requests.size.should eq(1)
      end
    end

    it "does not retry and leaves a failed connection as it was raised" do
      expect_raises(Socket::ConnectError) do
        Connection.basic.get("http://127.0.0.1:#{TransportSpec.closed_port}/")
      end
      TransportSpec.delays.should be_empty
    end

    it "sends every verb" do
      TransportSpec.with_server(ok) do |base, requests|
        client = Connection.basic
        client.get("#{base}/a")
        client.post("#{base}/b", "body")
        client.post("#{base}/b") { |request| request.body = "set in the block" }
        client.patch("#{base}/c", "patch")
        client.patch("#{base}/c") { |request| request.headers["X-A"] = "1" }
        client.delete("#{base}/d")
        client.delete("#{base}/d") { |request| request.headers["X-A"] = "1" }

        requests.map(&.method).should eq(%w[GET POST POST PATCH PATCH DELETE DELETE])
        requests[2].body.should eq("set in the block")
      end
    end

    it "rejects a request middleware it does not know" do
      expect_raises(ArgumentError, "Unknown request middleware: :xml") do
        Connection.basic { |faraday| faraday.request :xml }
      end
    end
  end

  describe ".download" do
    it "returns the bytes at a URL" do
      bytes = Bytes[0x89, 0x50, 0x4E, 0x47, 0x00, 0xFF]
      handler = ->(context : HTTP::Server::Context, _count : Int32) do
        context.response.content_type = "image/png"
        context.response.write(bytes)
      end
      TransportSpec.with_server(handler) do |base, requests|
        Connection.download("#{base}/cat.png").should eq(bytes)
        requests.first.headers["Authorization"]?.should be_nil
      end
    end

    it "follows redirects" do
      handler = ->(context : HTTP::Server::Context, count : Int32) do
        if count < 3
          context.response.status_code = 302
          context.response.headers["Location"] = count == 1 ? "/second" : "third"
        else
          context.response.print("arrived")
        end
      end
      TransportSpec.with_server(handler) do |base, requests|
        String.new(Connection.download(URI.parse("#{base}/first"))).should eq("arrived")
        requests.map(&.resource).should eq(%w[/first /second /third])
      end
    end

    it "gives up after too many redirects" do
      handler = ->(context : HTTP::Server::Context, _count : Int32) do
        context.response.status_code = 302
        context.response.headers["Location"] = "/again"
      end
      TransportSpec.with_server(handler) do |base, requests|
        expect_raises(CrystalLLM::Error, "Download from 127.0.0.1 failed with status 302") do
          Connection.download("#{base}/loop")
        end
        requests.size.should eq(Connection::REDIRECT_LIMIT + 1)
      end
    end

    it "refuses a redirect to a scheme that is not HTTP" do
      handler = ->(context : HTTP::Server::Context, _count : Int32) do
        context.response.status_code = 302
        context.response.headers["Location"] = "file:///etc/passwd"
      end
      TransportSpec.with_server(handler) do |base, _requests|
        expect_raises(CrystalLLM::Error, "Download from 127.0.0.1 redirected to an unsafe file URL") do
          Connection.download("#{base}/redirect")
        end
      end
    end

    it "refuses a redirect from HTTPS to plain HTTP" do
      certificate = File.expand_path("../fixtures/transport/localhost.crt", __DIR__)
      context = OpenSSL::SSL::Context::Server.new
      context.certificate_chain = certificate
      context.private_key = certificate.sub(/crt\z/, "key")
      server = HTTP::Server.new do |exchange|
        exchange.response.status_code = 302
        exchange.response.headers["Location"] = "http://127.0.0.1/logo.png"
      end
      address = server.bind_tls("127.0.0.1", 0, context)
      spawn { server.listen }
      Fiber.yield
      begin
        config = CrystalLLM::Configuration.new
        config.ssl = {verify: false}
        expect_raises(CrystalLLM::Error, "Download from 127.0.0.1 redirected to an unsafe http URL") do
          Connection.download("https://127.0.0.1:#{address.port}/logo.png", config)
        end
      ensure
        server.close
      end
    end

    it "raises for a redirect to a location that is not a URL" do
      handler = ->(context : HTTP::Server::Context, _count : Int32) do
        context.response.status_code = 302
        context.response.headers["Location"] = "http://[cdn.example.com/logo.png"
      end
      TransportSpec.with_server(handler) do |base, _requests|
        expect_raises(CrystalLLM::Error, "Download from 127.0.0.1 redirected to an invalid URL") do
          Connection.download("#{base}/logo.png")
        end
      end
    end

    it "raises for a redirect that names no location" do
      handler = ->(context : HTTP::Server::Context, _count : Int32) do
        context.response.status_code = 302
        context.response.print("<html>Moved</html>")
      end
      TransportSpec.with_server(handler) do |base, _requests|
        expect_raises(CrystalLLM::Error, "Download from 127.0.0.1 failed with status 302") do
          Connection.download("#{base}/logo.png")
        end
      end
    end

    it "raises for a download the server refuses" do
      handler = ->(context : HTTP::Server::Context, _count : Int32) { context.response.status_code = 403 }
      TransportSpec.with_server(handler) do |base, _requests|
        error = expect_raises(CrystalLLM::Error, "Download from 127.0.0.1 failed with status 403") do
          Connection.download("#{base}/private")
        end
        error.response.not_nil!.status.should eq(403)
      end
    end
  end

  describe "the catalog requests built on it" do
    it "fetches the published model registry, sending the ETag it has" do
      handler = ->(context : HTTP::Server::Context, _count : Int32) do
        if context.request.headers["If-None-Match"]? == %("v1")
          context.response.status_code = 304
          context.response.headers["ETag"] = %("v1")
        else
          TransportSpec.json(context, 200, %([{"id":"m","provider":"transport"}]), {"ETag" => %("v1")})
        end
      end
      TransportSpec.with_server(handler) do |base, _requests|
        source = CrystalLLM::Models::Registry::PublishedSource.new("#{base}/models.json")

        fresh = source.fetch
        fresh.models.not_nil!.map(&.id).should eq(["m"])
        fresh.etag.should eq(%("v1"))
        fresh.not_modified.should be_false

        unchanged = source.fetch(etag: %("v1"))
        unchanged.models.should be_nil
        unchanged.not_modified.should be_true
      end
    end

    it "reports a registry it could not fetch" do
      source = CrystalLLM::Models::Registry::PublishedSource.new("http://127.0.0.1:#{TransportSpec.closed_port}/models.json")

      expect_raises(CrystalLLM::ModelRegistryError, /Could not refresh the model registry/) { source.fetch }
    end

    it "requests the models.dev catalog when nothing stands in for it" do
      expect_raises(Exception, /Blocked external network request to models.dev/) do
        CrystalLLM::Models.fetch_models_dev_catalog
      end
    end
  end
end
