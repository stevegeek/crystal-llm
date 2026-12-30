# ported from spec/ruby_llm/providers/vertexai/credentials_spec.rb @ ruby_llm 2.3.0,
# and the Application Default Credentials example of vertexai_spec.rb. The
# token endpoint is a local server; the key is a throwaway one made for the run.
# The credentials JSON of `vertexai_credentials` names Google hosts only, so
# the examples that exchange an external account's token read it as
# Application Default Credentials.
#
# Not ported: the examples about the timeout of the Faraday default
# connection a token request goes through and about a proxy turned off on it
# (here a token request goes through `Transport::Connection.basic`, whose
# proxy is `http_proxy` or the environment's; `no_proxy` turns that off),
# about credentials that bring a connection of their own (googleauth's
# external accounts; the ones here use the same connection as the rest),
# and about a forked child (`Process.pid` cannot be stubbed;
# `Support::ProcessCache` forgets its entries in a child, see its spec).

require "../../spec_helper"
require "../../support/vertexai_provider"

private alias Credentials = CrystalLLM::Providers::VertexAI::Credentials
private alias GoogleAuth = CrystalLLM::Providers::VertexAI::GoogleAuth

private def config(key : String?, token_timeout : Float64? = nil) : CrystalLLM::Configuration
  config = CrystalLLM::Configuration.new
  config.vertexai_credentials = key
  config.vertexai_token_timeout = token_timeout
  config
end

private def authorization(key : String?, token_timeout : Float64? = nil) : String
  Credentials.for(config(key, token_timeout)).headers["Authorization"]
end

private def unused_handler : VertexSpec::Handler
  ->(context : HTTP::Server::Context, _request : TransportSpec::Request) { VertexSpec.reply(context, "{}", 404) }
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

# A workload identity federation configuration, with *fields* over it.
private def external_account(fields : Hash(String, JSON::Any) = {} of String => JSON::Any) : String
  JSON.parse(<<-JSON).as_h.merge(fields).to_json
    {"type": "external_account", "token_url": "https://sts.googleapis.com/v1/token",
     "audience": "//iam.googleapis.com/projects/1/locations/global/workloadIdentityPools/pool/providers/oidc",
     "subject_token_type": "urn:ietf:params:oauth:token-type:jwt",
     "credential_source": {"file": "/var/run/secrets/tokens/gcp-token"}}
    JSON
end

private def json(value) : JSON::Any
  JSON.parse(value.to_json)
end

# The Authorization header the Application Default Credentials *content*
# (the text of a credentials file) give.
private def default_authorization(content : String) : String
  header = ""
  with_files({"external.json" => content}) do |directory|
    with_env({"GOOGLE_APPLICATION_CREDENTIALS" => File.join(directory, "external.json")}) do
      header = Credentials.new(nil).headers["Authorization"]
    end
  end
  header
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

  describe "the proxy of a token request" do
    # 0.0.0.0 is no loopback address, so the environment's proxy applies.
    # Tokens are cached per key, so each example has its own.
    destination = "http://0.0.0.0:9/token"
    answer = ->(context : HTTP::Server::Context, _count : Int32) do
      TransportSpec.json(context, 200, {access_token: "proxied-token", expires_in: 3600}.to_json)
    end

    it "is http_proxy when the configuration has one" do
      TransportSpec.with_server(answer) do |proxy, requests|
        CrystalLLM.config.http_proxy = proxy
        with_env({"http_proxy" => "http://127.0.0.1:9"}) do
          key = VertexSpec.service_account_key(destination, "configured-proxy@example.test")
          authorization(key, token_timeout: 10.0).should eq("Bearer proxied-token")
        end
        requests.map(&.resource).should eq([destination])
      end
    end

    it "comes from the environment when it does not" do
      TransportSpec.with_server(answer) do |proxy, requests|
        with_env({"http_proxy" => proxy}) do
          key = VertexSpec.service_account_key(destination, "environment-proxy@example.test")
          authorization(key, token_timeout: 10.0).should eq("Bearer proxied-token")
        end
        requests.map(&.resource).should eq([destination])
      end
    end

    it "is none for a host of no_proxy" do
      TransportSpec.with_server(answer) do |proxy, requests|
        with_env({"http_proxy" => proxy, "no_proxy" => "0.0.0.0"}) do
          key = VertexSpec.service_account_key(destination, "no-proxy@example.test")
          expect_raises(GoogleAuth::AuthorizationError) { authorization(key, token_timeout: 10.0) }
        end
        requests.should be_empty
      end
    end
  end

  it "shares credentials only between configurations with the same token timeout" do
    key = VertexSpec.service_account_key("http://127.0.0.1:9/token")
    credentials = Credentials.for(config(key, 3.0))

    Credentials.for(config(key, 3.0)).should be(credentials)
    Credentials.for(config(key, 5.0)).should_not be(credentials)
  end

  describe "with vertexai_credentials" do
    it "builds the credentials the type of the JSON names" do
      Credentials.for(config(external_account)).authorizer.should be_a(GoogleAuth::IdentityPoolCredentials)
    end

    it "fetches one access token for every provider that shares the credentials" do
      VertexSpec.with_base(unused_handler) do |base|
        VertexSpec.tokens = %w[token-1 token-2 token-3]
        user = {type: "authorized_user", client_id: "client", client_secret: "secret", refresh_token: "refresh-a",
                token_uri: "#{base}/token"}.to_json

        Array.new(3) { authorization(user) }.should eq(["Bearer token-1"] * 3)
        VertexSpec.token_requests.size.should eq(1)
      end
    end

    it "builds service account credentials from a service account key, with or without a type" do
      key = VertexSpec.service_account_key("http://127.0.0.1:9/token")

      [key, JSON.parse(key).as_h.reject("type").to_json].each do |text|
        Credentials.for(config(text)).authorizer.should be_a(GoogleAuth::ServiceAccountCredentials)
      end
    end

    it "refuses a type it does not support" do
      impersonated = {type:                              "impersonated_service_account",
                      service_account_impersonation_url: "https://example.test"}.to_json

      expect_raises(CrystalLLM::ConfigurationError, /"impersonated_service_account" is not supported/) do
        Credentials.for(config(impersonated))
      end
      ["{}", %({"client_email":"crystal@test-project.iam.gserviceaccount.com"}), %({"private_key":"key"})].each do |text|
        expect_raises(CrystalLLM::ConfigurationError, /type nil is not supported/) { Credentials.for(config(text)) }
      end
    end

    it "refuses a service account key without its email and key" do
      expect_raises(CrystalLLM::ConfigurationError, /client_email and private_key/) do
        Credentials.new(%({"type": "service_account"}))
      end
    end

    it "refuses invalid JSON and JSON that is not an object" do
      expect_raises(CrystalLLM::ConfigurationError, /is not valid JSON/) { Credentials.for(config("{not json")) }
      ["[]", %("service_account"), "null"].each do |text|
        expect_raises(CrystalLLM::ConfigurationError, /must be a JSON object/) { Credentials.for(config(text)) }
      end
    end

    {"executable"               => json({command: "id"}),
     "url"                      => json("http://169.254.169.254/token"),
     "region_url"               => json("http://169.254.169.254/latest/meta-data/placement/availability-zone"),
     "imdsv2_session_token_url" => json("http://169.254.169.254/latest/api/token"),
    }.each do |key, value|
      it "refuses an external_account with credential_source #{key}" do
        source = JSON::Any.new({"file" => JSON::Any.new("/tmp/token"), key => value})

        expect_raises(CrystalLLM::ConfigurationError, /credential_source #{key}\z/) do
          Credentials.for(config(external_account({"credential_source" => source})))
        end
      end
    end

    %w[token_url service_account_impersonation_url].each do |name|
      it "refuses an external_account whose #{name} is not a Google API" do
        ["https://attacker.example/token", "http://sts.googleapis.com/v1/token",
         "https://googleapis.com.attacker.example/x", "https://user@sts.googleapis.com/v1/token",
         "https://sts.googleapis.com:8443/v1/token", "not a url"].each do |url|
          expect_raises(CrystalLLM::ConfigurationError, "#{name} must be an https://*.googleapis.com URL") do
            Credentials.for(config(external_account({name => JSON::Any.new(url)})))
          end
        end
      end
    end

    it "refuses an external_account without a token_url or a credential_source" do
      {"token_url"         => /token_url must be/,
       "credential_source" => /missing the credential_source/}.each do |name, message|
        text = JSON.parse(external_account).as_h.reject(name).to_json
        expect_raises(CrystalLLM::ConfigurationError, message) { Credentials.for(config(text)) }
      end
    end

    it "accepts an external_account that impersonates a service account" do
      url = "https://iamcredentials.googleapis.com/v1/projects/-/serviceAccounts/" \
            "sa@p.iam.gserviceaccount.com:generateAccessToken"
      text = external_account({"service_account_impersonation_url" => JSON::Any.new(url)})

      Credentials.for(config(text)).authorizer.should be_a(GoogleAuth::IdentityPoolCredentials)
    end

    it "refuses a token timeout with an external_account" do
      expect_raises(CrystalLLM::ConfigurationError, /vertexai_token_timeout does not apply to external_account/) do
        Credentials.for(config(external_account, 5.0))
      end
    end
  end

  # Additions: what googleauth does for ruby_llm.
  describe "external accounts" do
    it "exchanges the subject token of a file at the token endpoint" do
      VertexSpec.with_base(unused_handler) do |base|
        with_files({"subject" => "subject-jwt"}) do |directory|
          default_authorization(external_account({
            "token_url"         => json("#{base}/token"),
            "credential_source" => json({file: File.join(directory, "subject")}),
          })).should eq("Bearer test-token")
        end

        form(VertexSpec.token_requests.first).to_h.should eq({
          "grant_type"           => "urn:ietf:params:oauth:grant-type:token-exchange",
          "requested_token_type" => "urn:ietf:params:oauth:token-type:access_token",
          "scope"                => CrystalLLM::Providers::VertexAI::SCOPES.join(' '),
          "subject_token"        => "subject-jwt",
          "audience"             => "//iam.googleapis.com/projects/1/locations/global/workloadIdentityPools/pool/providers/oidc",
          "subject_token_type"   => "urn:ietf:params:oauth:token-type:jwt",
        })
      end
    end

    it "reads the subject token from the JSON a URL answers with" do
      router = VertexSpec::Router.new.json("GET", /\A\/subject\z/, {id_token: "from-url"})
      VertexSpec.with_base(router.handler) do |base, requests|
        default_authorization(external_account({
          "token_url"         => json("#{base}/token"),
          "credential_source" => json({url: "#{base}/subject", headers: {"X-Source" => "yes"},
                                       format: {type: "json", subject_token_field_name: "id_token"}}),
        })).should eq("Bearer test-token")

        requests.first.headers["X-Source"].should eq("yes")
        form(VertexSpec.token_requests.first)["subject_token"].should eq("from-url")
      end
    end

    it "trades the federated token for one of the service account it impersonates" do
      expiry = (Time.utc + 1.hour).to_rfc3339
      router = VertexSpec::Router.new.json("POST", /:generateAccessToken\z/,
        {accessToken: "impersonated-token", expireTime: expiry})
      VertexSpec.with_base(router.handler) do |base, requests|
        with_files({"subject" => "subject-jwt"}) do |directory|
          default_authorization(external_account({
            "token_url"                         => json("#{base}/token"),
            "credential_source"                 => json({file: File.join(directory, "subject")}),
            "service_account_impersonation_url" => json("#{base}/v1/sa:generateAccessToken"),
          })).should eq("Bearer impersonated-token")
        end

        form(VertexSpec.token_requests.first)["scope"].should eq("https://www.googleapis.com/auth/iam")
        requests.first.headers["Authorization"].should eq("Bearer test-token")
        VertexSpec.body(requests.first).should eq(json({scope: CrystalLLM::Providers::VertexAI::SCOPES}))
      end
    end

    it "raises when the subject token cannot be read" do
      expect_raises(GoogleAuth::AuthorizationError, /was not found/) do
        default_authorization(external_account({"credential_source" => json({file: "/nonexistent/subject"})}))
      end
    end

    it "refuses AWS credentials and executables" do
      aws = {"subject_token_type" => json("urn:ietf:params:aws:token-type:aws4_request")}
      executable = {"credential_source" => json({executable: {command: "id"}})}
      [aws, executable].each do |fields|
        expect_raises(CrystalLLM::ConfigurationError, /AWS credentials or an executable are not supported/) do
          default_authorization(external_account(fields))
        end
      end
    end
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
      with_files({"impersonated.json" => %({"type": "impersonated_service_account"})}) do |directory|
        with_env({"GOOGLE_APPLICATION_CREDENTIALS" => File.join(directory, "impersonated.json")}) do
          expect_raises(CrystalLLM::ConfigurationError, /"impersonated_service_account" are not supported/) do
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
