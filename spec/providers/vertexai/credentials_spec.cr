# ported from spec/ruby_llm/providers/vertexai/credentials_spec.rb @ ruby_llm 2.2.3,
# and the Application Default Credentials example of vertexai_spec.rb. The
# token endpoint is a local server; the key is a throwaway one made for the run.
#
# Not ported: the examples about the Faraday default connection a token
# request goes through (its timeout, its proxy, and the proxy of the
# environment; here a token request goes through `Transport::Connection.basic`),
# about credentials that bring a connection of their own (googleauth's
# external accounts, which are not supported), and about a forked child
# (`Process.pid` cannot be stubbed; `Support::ProcessCache` forgets its entries
# in a child, see its spec).

require "../../spec_helper"
require "../../support/vertexai_provider"

private alias Credentials = CrystalLLM::Providers::VertexAI::Credentials
private alias GoogleAuth = CrystalLLM::Providers::VertexAI::GoogleAuth

private def config(key : String?, token_timeout : Float64? = nil) : CrystalLLM::Configuration
  config = CrystalLLM::Configuration.new
  config.vertexai_service_account_key = key
  config.vertexai_token_timeout = token_timeout
  config
end

private def authorization(key : String?, token_timeout : Float64? = nil) : String
  Credentials.for(config(key, token_timeout)).headers["Authorization"]
end

private def unused_handler : VertexSpec::Handler
  ->(context : HTTP::Server::Context, _request : TransportSpec::Request) { VertexSpec.reply(context, "{}", 404) }
end

# Runs the block with *variables* set in the environment, restoring them after.
private def with_env(variables : Hash(String, String?), &) : Nil
  saved = variables.keys.to_h { |name| {name, ENV[name]?} }
  variables.each { |name, value| value ? (ENV[name] = value) : ENV.delete(name) }
  begin
    yield
  ensure
    saved.each { |name, value| value ? (ENV[name] = value) : ENV.delete(name) }
  end
end

# A directory with *files* in it, removed after the block.
private def with_files(files : Hash(String, String), & : String ->) : Nil
  directory = File.tempname("vertexai-credentials")
  Dir.mkdir(directory)
  files.each { |name, content| File.write(File.join(directory, name), content) }
  begin
    yield directory
  ensure
    files.each_key { |name| File.delete?(File.join(directory, name)) }
    Dir.delete(directory)
  end
end

private def form(request : TransportSpec::Request) : URI::Params
  URI::Params.parse(request.body)
end

describe CrystalLLM::Providers::VertexAI::Credentials do
  it "fetches one access token for every provider that shares a service account key" do
    VertexSpec.with_base(unused_handler) do |base|
      VertexSpec.tokens = %w[token-1 token-2 token-3]
      key = VertexSpec.service_account_key("#{base}/token")

      Array.new(3) { authorization(key) }.should eq(["Bearer token-1"] * 3)
      VertexSpec.token_requests.size.should eq(1)
    end
  end

  it "exchanges a signed assertion for the token" do
    VertexSpec.with_base(unused_handler) do |base|
      key = VertexSpec.service_account_key("#{base}/token", "crystal@test-project.iam.gserviceaccount.com")
      authorization(key)

      fields = form(VertexSpec.token_requests.first)
      fields["grant_type"].should eq("urn:ietf:params:oauth:grant-type:jwt-bearer")
      public_key = OpenSSL::PKey::RSA.new(VertexSpec.private_key).public_key.to_pem
      claims, header = JWT.decode(fields["assertion"], public_key, JWT::Algorithm::RS256)
      header["alg"].should eq("RS256")
      claims["iss"].should eq("crystal@test-project.iam.gserviceaccount.com")
      claims["aud"].should eq("#{base}/token")
      claims["scope"].should eq(CrystalLLM::Providers::VertexAI::SCOPES.join(' '))
      (claims["exp"].as_i64 - claims["iat"].as_i64).should eq(3600)
    end
  end

  it "never shares a token between service account keys" do
    VertexSpec.with_base(unused_handler) do |base|
      VertexSpec.tokens = %w[token-1 token-2 token-3]
      tenant_a = VertexSpec.service_account_key("#{base}/token", "tenant-a@test-project.iam.gserviceaccount.com")
      tenant_b = VertexSpec.service_account_key("#{base}/token", "tenant-b@test-project.iam.gserviceaccount.com")

      [authorization(tenant_a), authorization(tenant_b), authorization(tenant_a)]
        .should eq(["Bearer token-1", "Bearer token-2", "Bearer token-1"])
      VertexSpec.token_requests.size.should eq(2)
    end
  end

  it "fetches a new one when the token is about to expire" do
    VertexSpec.with_base(unused_handler) do |base|
      VertexSpec.tokens = %w[token-1 token-2 token-3]
      VertexSpec.token_lifetimes = [30, 3600]
      key = VertexSpec.service_account_key("#{base}/token")

      Array.new(3) { authorization(key) }.should eq(["Bearer token-1", "Bearer token-2", "Bearer token-2"])
      VertexSpec.token_requests.size.should eq(2)
    end
  end

  it "fetches one token when fibers ask for it together" do
    VertexSpec.with_base(unused_handler) do |base|
      VertexSpec.tokens = %w[token-1 token-2]
      VertexSpec.token_latency = 0.1.seconds
      key = VertexSpec.service_account_key("#{base}/token")
      results = Channel(String).new(8)

      8.times { spawn { results.send(authorization(key)) } }
      headers = Array.new(8) { results.receive }

      headers.uniq.should eq(["Bearer token-1"])
      VertexSpec.token_requests.size.should eq(1)
    end
  end

  it "gives up on the token after the token timeout" do
    silent = TCPServer.new("127.0.0.1", 0)
    accepted = [] of TCPSocket
    spawn { while socket = silent.accept?
      accepted << socket
    end }
    begin
      key = VertexSpec.service_account_key("http://127.0.0.1:#{silent.local_address.port}/token")
      credentials = Credentials.new(key, token_timeout: 0.1)

      started = Time.instant
      expect_raises(GoogleAuth::AuthorizationError) { credentials.headers }
      (Time.instant - started).should be < 5.seconds
    ensure
      silent.close
      accepted.each(&.close)
    end
  end

  it "shares credentials only between configurations with the same token timeout" do
    key = VertexSpec.service_account_key("http://127.0.0.1:9/token")
    credentials = Credentials.for(config(key, 3.0))

    Credentials.for(config(key, 3.0)).should be(credentials)
    Credentials.for(config(key, 5.0)).should_not be(credentials)
  end

  it "refuses a key that is not a service account key" do
    expect_raises(CrystalLLM::ConfigurationError, /client_email and private_key/) do
      Credentials.new(%({"type": "service_account"}))
    end
    expect_raises(CrystalLLM::ConfigurationError, /JSON object/) { Credentials.new("not json") }
  end

  describe "Application Default Credentials" do
    it "reads the credentials file GOOGLE_APPLICATION_CREDENTIALS names" do
      VertexSpec.with_base(unused_handler) do |base|
        user = {type: "authorized_user", client_id: "client", client_secret: "secret", refresh_token: "refresh",
                token_uri: "#{base}/token"}.to_json
        with_files({"credentials.json" => user}) do |directory|
          with_env({"GOOGLE_APPLICATION_CREDENTIALS" => File.join(directory, "credentials.json")}) do
            authorization(nil).should eq("Bearer test-token")
          end
        end

        fields = form(VertexSpec.token_requests.first)
        {fields["grant_type"], fields["client_id"], fields["client_secret"], fields["refresh_token"]}
          .should eq({"refresh_token", "client", "secret", "refresh"})
      end
    end

    it "reads a service account key file" do
      VertexSpec.with_base(unused_handler) do |base|
        with_files({"key.json" => VertexSpec.service_account_key("#{base}/token")}) do |directory|
          with_env({"GOOGLE_APPLICATION_CREDENTIALS" => File.join(directory, "key.json")}) do
            authorization(nil).should eq("Bearer test-token")
            Credentials.for(config(nil)).authorizer.should be_a(GoogleAuth::ServiceAccountCredentials)
          end
        end
      end
    end

    it "reads gcloud's application default credentials" do
      VertexSpec.with_base(unused_handler) do |base|
        user = {type: "authorized_user", client_id: "client", client_secret: "secret", refresh_token: "refresh",
                token_uri: "#{base}/token"}.to_json
        with_files({"application_default_credentials.json" => user}) do |directory|
          with_env({"GOOGLE_APPLICATION_CREDENTIALS" => nil, "CLOUDSDK_CONFIG" => directory}) do
            authorization(nil).should eq("Bearer test-token")
          end
        end
      end
    end

    it "asks the metadata server for the scopes Vertex AI needs" do
      seen = [] of String
      handler = ->(context : HTTP::Server::Context, _count : Int32) do
        request = context.request
        seen << request.resource
        context.response.headers["Metadata-Flavor"] = "Google"
        if request.path.ends_with?("/token")
          request.headers["Metadata-Flavor"]?.should eq("Google")
          TransportSpec.json(context, 200, {access_token: "metadata-token", expires_in: 3600}.to_json)
        else
          context.response.print("ok")
        end
      end
      TransportSpec.with_server(handler) do |base|
        with_files({} of String => String) do |directory|
          with_env({"GOOGLE_APPLICATION_CREDENTIALS" => nil, "CLOUDSDK_CONFIG" => directory,
                    "GCE_METADATA_HOST" => base.lchop("http://")}) do
            Credentials.cache.clear
            authorization(nil).should eq("Bearer metadata-token")
            Credentials.cache.clear
          end
        end
      end

      seen.last.should eq("/computeMetadata/v1/instance/service-accounts/default/token?" \
                          "#{URI::Params.encode({"scopes" => CrystalLLM::Providers::VertexAI::SCOPES.join(',')})}")
    end

    it "says how to provide credentials when it finds none" do
      with_files({} of String => String) do |directory|
        with_env({"GOOGLE_APPLICATION_CREDENTIALS" => nil, "CLOUDSDK_CONFIG" => directory,
                  "GCE_METADATA_HOST" => "127.0.0.1:#{TransportSpec.closed_port}"}) do
          expect_raises(CrystalLLM::ConfigurationError, /Could not load the default credentials for Vertex AI/) do
            Credentials.new(nil)
          end
        end
      end
    end

    it "refuses a credentials file of a kind it does not support" do
      with_files({"external.json" => %({"type": "external_account"})}) do |directory|
        with_env({"GOOGLE_APPLICATION_CREDENTIALS" => File.join(directory, "external.json")}) do
          expect_raises(CrystalLLM::ConfigurationError, /"external_account" are not supported/) do
            Credentials.new(nil)
          end
        end
      end
    end

    it "keys shared credentials by the credentials file" do
      Credentials.cache.clear
      with_files({"a.json" => VertexSpec.service_account_key("http://127.0.0.1:9/token"),
                  "b.json" => VertexSpec.service_account_key("http://127.0.0.1:9/token")}) do |directory|
        a = with_env_value("GOOGLE_APPLICATION_CREDENTIALS", File.join(directory, "a.json")) { Credentials.for(config(nil)) }
        b = with_env_value("GOOGLE_APPLICATION_CREDENTIALS", File.join(directory, "b.json")) { Credentials.for(config(nil)) }

        a.should_not be(b)
      end
      Credentials.cache.clear
    end
  end
end

private def with_env_value(name : String, value : String, & : -> Credentials) : Credentials
  result = nil
  with_env({name => value}) { result = yield }
  result.not_nil!
end
