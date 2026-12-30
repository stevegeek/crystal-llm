# Crystal-only: the proxy the environment names (Transport::EnvironmentProxy),
# and its use by every connection. The expected answers of the table are those
# of Ruby 4.0's `URI#find_proxy`, which Faraday asks. Hosts under `.invalid`
# never resolve; `0.0.0.0` reaches a local server without being a loopback
# address, which no environment proxies.
require "../spec_helper"
require "../support/transport_helpers"

private alias EnvironmentProxy = CrystalLLM::Transport::EnvironmentProxy
private alias Connection = CrystalLLM::Transport::Connection

private def proxy_for(url : String, env : Hash(String, String)) : String?
  EnvironmentProxy.for(URI.parse(url), env: env).try(&.to_s)
end

private PROXY = "http://proxy.test:3128"

# Runs the block with a proxy answering *body* and the requests it received.
private def with_proxy(& : String, Array(TransportSpec::Request) ->) : Nil
  handler = ->(context : HTTP::Server::Context, _count : Int32) do
    TransportSpec.json(context, 200, %({"via": "proxy"}))
  end
  TransportSpec.with_server(handler) { |proxy, requests| yield proxy, requests }
end

private def get(url : String, http_proxy : String? = nil) : CrystalLLM::Transport::Response
  config = TransportSpec.config("http://0.0.0.0:9/v1")
  config.http_proxy = http_proxy
  Connection.basic(config).get(url)
end

describe CrystalLLM::Transport::EnvironmentProxy do
  describe ".for" do
    it "reads the variable of the URL's scheme, the lowercase one first" do
      proxy_for("http://api.invalid/v1", {"http_proxy" => PROXY}).should eq(PROXY)
      proxy_for("https://api.invalid/v1", {"http_proxy" => PROXY}).should be_nil
      proxy_for("https://api.invalid/v1", {"https_proxy" => PROXY}).should eq(PROXY)
      proxy_for("http://api.invalid/v1", {"https_proxy" => PROXY}).should be_nil
      proxy_for("http://api.invalid", {"HTTP_PROXY" => PROXY}).should eq(PROXY)
      proxy_for("https://api.invalid", {"HTTPS_PROXY" => PROXY}).should eq(PROXY)
      proxy_for("https://api.invalid", {"https_proxy" => PROXY, "HTTPS_PROXY" => "http://other.test:1"}).should eq(PROXY)
      proxy_for("https://api.invalid", {"all_proxy" => PROXY}).should be_nil
      proxy_for("https://api.invalid", {"https_proxy" => ""}).should be_nil
      proxy_for("https://api.invalid", {} of String => String).should be_nil
    end

    it "never proxies a loopback address, or a name for one" do
      %w[http://127.0.0.1:8080 http://127.1.2.3 http://[::1]:80 http://localhost].each do |url|
        proxy_for(url, {"http_proxy" => PROXY}).should be_nil
      end
      proxy_for("http://0.0.0.0", {"http_proxy" => PROXY}).should eq(PROXY)
      proxy_for("http://10.0.0.1", {"http_proxy" => PROXY}).should eq(PROXY)
    end

    it "never proxies a link-local address, where cloud credentials are handed out" do
      proxy_for("http://169.254.169.254/latest", {"http_proxy" => PROXY}).should be_nil
      proxy_for("http://169.254.170.2", {"http_proxy" => PROXY}).should be_nil
    end

    it "reads the value as http_proxy of the configuration is read" do
      EnvironmentProxy.for(URI.parse("http://api.invalid"), env: {"http_proxy" => "http://user:p%40ss@proxy.test:3128"})
        .not_nil!.authorization.should eq("Basic #{Base64.strict_encode("user:p@ss")}")
      proxy_for("http://api.invalid", {"http_proxy" => "proxy.test:3128"}).should eq(PROXY)
      proxy_for("http://api.invalid", {"http_proxy" => "socks5://proxy.test"}).should eq("socks5://proxy.test:1080")
    end

    [
      {"https://api.invalid", "api.invalid", true},
      {"https://API.Invalid", "api.INVALID", true},
      {"https://eu.api.invalid", "api.invalid", true},
      {"https://myapi.invalid", "api.invalid", false},
      {"https://eu.api.invalid", ".api.invalid", true},
      {"https://api.invalid", ".api.invalid", false},
      {"https://api.invalid", "*", false},
      {"https://api.invalid", "", false},
      {"https://api.invalid", "one.test,api.invalid", true},
      {"https://api.invalid", "one.test api.invalid", true},
      {"https://api.invalid", "api.invalid:443", true},
      {"https://api.invalid:8443", "api.invalid:443", false},
      {"https://api.invalid:8443", "api.invalid:8443", true},
      {"https://api.invalid:8443", "api.invalid", true},
      {"https://10.1.2.3", "10.1.2.3", true},
      {"https://10.1.2.3", "10.0.0.0/8", true},
      {"https://11.1.2.3", "10.0.0.0/8", false},
      {"https://10.1.2.3", "10.1.0.0/255.255.0.0", true},
      {"https://10.2.2.3", "10.1.0.0/255.255.0.0", false},
      {"https://10.1.2.3", "10.1.0.0/255.0.255.0", false},
      {"https://10.1.2.3", "0.0.0.0/0", true},
      {"https://10.1.2.3", "10.1.2.4/31", false},
      {"https://10.1.2.3", "10.1.2.2/31", true},
      {"https://10.1.2.3", "10.0.0.0/33", false},
      {"https://10.1.2.3", "10.0.0.0/", false},
      {"https://[fd00::1]", "10.0.0.0/8", false},
      {"https://api.invalid", "10.0.0.0/8", false},
    ].each do |url, no_proxy, direct|
      it "#{direct ? "reaches" : "proxies"} #{url} #{direct ? "directly " : ""}with no_proxy #{no_proxy.inspect}" do
        proxy_for(url, {"https_proxy" => PROXY, "no_proxy" => no_proxy}).should eq(direct ? nil : PROXY)
        proxy_for(url, {"https_proxy" => PROXY, "NO_PROXY" => no_proxy}).should eq(direct ? nil : PROXY)
      end
    end

    it "takes no proxy from a CGI client's Proxy header" do
      cgi = {"REQUEST_METHOD" => "GET"}
      proxy_for("http://api.invalid", cgi.merge({"HTTP_PROXY" => PROXY})).should be_nil
      proxy_for("http://api.invalid", cgi.merge({"http_proxy" => PROXY})).should eq(PROXY)
      proxy_for("http://api.invalid", cgi.merge({"http_proxy" => PROXY, "HTTP_PROXY" => "http://evil.test"})).should eq(PROXY)
      proxy_for("http://api.invalid", cgi.merge({"HTTP_PROXY" => "http://evil.test", "CGI_HTTP_PROXY" => PROXY}))
        .should eq(PROXY)
      proxy_for("https://api.invalid", cgi.merge({"HTTPS_PROXY" => PROXY})).should eq(PROXY)
    end
  end

  describe "a connection" do
    it "sends each request through the proxy the environment names at that moment" do
      with_proxy do |proxy, requests|
        config = TransportSpec.config("http://0.0.0.0:9/v1")
        config.max_retries = 0
        connection = Connection.new(TransportSpec.provider(config), config)

        with_env({"http_proxy" => proxy}) { connection.get("models").body["via"].should eq("proxy") }

        requests.map(&.resource).should eq(["http://0.0.0.0:9/v1/models"])
        expect_raises(CrystalLLM::ConnectionError) { connection.get("models") }
        requests.size.should eq(1)
      end
    end

    it "asks it for a tunnel to a TLS destination" do
      refuse = ->(context : HTTP::Server::Context, _count : Int32) { context.response.status_code = 403; nil }
      TransportSpec.with_server(refuse) do |proxy, requests|
        with_env({"https_proxy" => proxy}) do
          expect_raises(IO::Error, /Proxy refused the tunnel to 0.0.0.0:9 with status 403/) { get("https://0.0.0.0:9/") }
        end
        requests.first.method.should eq("CONNECT")
      end
    end

    it "prefers http_proxy of the configuration" do
      with_proxy do |configured, configured_requests|
        with_proxy do |ambient, ambient_requests|
          with_env({"http_proxy" => ambient}) do
            get("http://0.0.0.0:9/", http_proxy: configured).status.should eq(200)
          end
          {configured_requests.size, ambient_requests.size}.should eq({1, 0})
        end
      end
    end

    it "leaves the hosts of no_proxy alone" do
      with_proxy do |proxy, requests|
        with_env({"http_proxy" => proxy, "no_proxy" => "0.0.0.0"}) do
          expect_raises(IO::Error) { get("http://0.0.0.0:9/") }
        end
        requests.should be_empty
      end
    end

    it "holds the proxy to the spec safeguard" do
      with_env({"http_proxy" => "http://proxy.example.test:8080"}) do
        expect_raises(Exception, /Blocked external network request to proxy.example.test/) { get("http://0.0.0.0:9/") }
      end
    end
  end

  it "starts the suite with no proxy variable set" do
    ENV.keys.select(&.matches?(/_proxy\z/i)).should be_empty
  end
end
