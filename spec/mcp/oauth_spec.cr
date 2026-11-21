# ported from spec/ruby_llm/mcp/oauth_spec.rb @ ruby_llm 2.2.3
#
# Upstream stubs every host with WebMock; here each is a loopback host
# (spec/support/oauth_helpers.cr), so hosts differ by port and error messages
# name 127.0.0.1. The grants, DPoP, and the store and capability examples
# live in oauth_grants_spec.cr, oauth_dpop_spec.cr, and oauth_api_spec.cr.
require "../spec_helper"
require "../support/oauth_helpers"

class OAuthParamsOffline < CrystalLLM::MCP
  url { OAuthSpec.server_url }
  inputs user : String
  oauth owner: :user, authorization_params: {access_type: "offline", prompt: "consent"}
end

# Upstream reads the whole Hash from a lambda; here each value may be one.
class OAuthParamsHint < CrystalLLM::MCP
  url { OAuthSpec.server_url }
  inputs user : String
  oauth owner: :user, authorization_params: {login_hint: -> { "#{user}@example.com" }}
end

class OAuthWriter < CrystalLLM::MCP
  url { OAuthSpec.server_url }
  inputs user : String
  oauth owner: :user, scopes: ["issues:write"]
end

class OAuthScoped < CrystalLLM::MCP
  url { OAuthSpec.server_url }
  inputs user : String
  oauth owner: :user, scopes: %w[issues:read]
end

class OAuthSlack < CrystalLLM::MCP
  url { OAuthSpec.server_url }
  oauth client_id: "slack-app", client_secret: "shh"
end

class OAuthPreRegistered < CrystalLLM::MCP
  url { OAuthSpec.server_url }
  inputs app : String
  oauth client_id: :app, client_secret: "shh"
end

class OAuthImpostor < CrystalLLM::MCP
  url { OAuthSpec.impostor_url }
  oauth
end

module OAuthSpec
  class_property impostor_url = ""
end

private def linear : OAuthLinear
  OAuthLinear.new(user: "ada")
end

private def redirect_uri : String
  OAuthSpec::REDIRECT_URI
end

private def store
  OAuthSpec.store
end

private def key : String
  OAuthSpec.key
end

private def callback(url : String) : Hash(String, String)
  OAuthSpec.callback(url)
end

private def server_url : String
  OAuthSpec.server_url
end

private def oauth : CrystalLLM::MCP::OAuth
  CrystalLLM::MCP::OAuth.new(server_url, owner: "ada")
end

private def with_access_token(token : String) : Nil
  store.write(key, store.read(key).not_nil!.merge({"access_token" => JSON::Any.new(token)}))
end

private def expire! : Nil
  store.write(key, store.read(key).not_nil!.merge({"expires_at" => JSON::Any.new(0_i64)}))
end

describe CrystalLLM::MCP::OAuth do
  before_each { OAuthSpec.setup }

  it "is not authorized before the owner authorizes it" do
    linear.authorized?.should be_false
  end

  it "uses the token another instance stored after it started the authorization" do
    mcp = linear
    url = mcp.authorization_url(redirect_uri: redirect_uri)

    linear.authorize(callback(url))

    mcp.authorized?.should be_true
    mcp.tools.should be_empty
  end

  describe "deauthorizing during an authorization" do
    it "stays deauthorized when another thread forgets the credentials during the code exchange" do
      url = linear.authorization_url(redirect_uri: redirect_uri)
      requested = Channel(Nil).new(1)
      answer = Channel(Nil).new(1)
      OAuthSpec.auth.on("POST", "/token") do
        requested.send(nil)
        answer.receive
        OAuthSpec::Answer.json({access_token: "access-1", refresh_token: "refresh-1", expires_in: 3600})
      end
      authorizing = OAuthSpec.worker { linear.authorize(callback(url)); nil }
      OAuthSpec.pop(requested)
      forgetting = OAuthSpec.worker { linear.deauthorize; nil }
      OAuthSpec.wait_until { OAuthSpec.lockers(key) == 2 }
      answer.send(nil)
      authorizing.join
      forgetting.join

      store.read(key).should be_nil
      linear.authorized?.should be_false
    end

    it "refuses the callback of an authorization another instance forgot" do
      client = oauth
      url = client.authorization_url(redirect_uri: redirect_uri)
      linear.deauthorize

      expect_raises(CrystalLLM::MCP::Error, "No authorization in progress") { client.authorize(callback(url)) }
      store.read(key).should be_nil
    end

    it "starts an authorization without the tokens another instance forgot" do
      mcp = linear
      mcp.authorize(callback(mcp.authorization_url(redirect_uri: redirect_uri)))
      linear.deauthorize

      mcp.authorization_url(redirect_uri: redirect_uri)

      store.read(key).not_nil!.keys.should eq(["pending"])
      linear.authorized?.should be_false
    end

    it "authorizes again with a new authorization after forgetting one" do
      linear.authorization_url(redirect_uri: redirect_uri)
      linear.deauthorize
      url = linear.authorization_url(redirect_uri: redirect_uri)

      linear.authorize(callback(url))

      linear.authorized?.should be_true
    end
  end

  it "starts an authorization with PKCE, the resource, and the challenged scope" do
    url = linear.authorization_url(redirect_uri: redirect_uri)
    params = OAuthSpec.query(url)

    url.should start_with("#{OAuthSpec.issuer}/authorize?")
    {"client_id" => "registered", "code_challenge_method" => "S256", "resource" => server_url,
     "scope" => "issues:read", "redirect_uri" => redirect_uri}.each { |name, value| params[name].should eq(value) }
    registrations = OAuthSpec.auth.hits("POST", "/register").select do |hit|
      {hit.json["application_type"], hit.json["token_endpoint_auth_method"]} == {"web", "none"}
    end
    registrations.should_not be_empty
  end

  it "keeps the query of the authorization endpoint" do
    OAuthSpec.auth.on("GET", "/.well-known/oauth-authorization-server", OAuthSpec::Answer.json(
      OAuthSpec.authorization_server(authorization_endpoint: "#{OAuthSpec.issuer}/authorize?p=b2c_1_signin")))

    params = OAuthSpec.query(linear.authorization_url(redirect_uri: redirect_uri))

    {"p" => "b2c_1_signin", "response_type" => "code", "client_id" => "registered"}.each do |name, value|
      params[name].should eq(value)
    end
  end

  describe "authorization_params:" do
    it "adds extra parameters to the authorization URL" do
      google = OAuthParamsOffline.new(user: "ada")

      params = OAuthSpec.query(google.authorization_url(redirect_uri: redirect_uri))

      {"access_type" => "offline", "prompt" => "consent", "client_id" => "registered"}.each do |name, value|
        params[name].should eq(value)
      end
    end

    it "reads them from a block on the instance" do
      google = OAuthParamsHint.new(user: "ada")

      params = OAuthSpec.query(google.authorization_url(redirect_uri: redirect_uri))

      params["login_hint"].should eq("ada@example.com")
    end

    it "refuses the parameters CrystalLLM sets itself" do
      %w[client_id redirect_uri state code_challenge code_challenge_method response_type resource scope].each do |name|
        expect_raises(ArgumentError, /#{name}/) do
          CrystalLLM.mcp(url: server_url, oauth: {owner: "ada", authorization_params: {name => "x"}})
        end
      end
      expect_raises(ArgumentError, /scope/) do
        CrystalLLM::MCP::OAuth.new(server_url, owner: "ada", authorization_params: -> { {"scope" => "all"} })
          .authorization_url(redirect_uri: redirect_uri)
      end
    end
  end

  it "registers for the scopes it requests, and again when it needs more" do
    linear.authorization_url(redirect_uri: redirect_uri)
    url = linear.authorization_url(redirect_uri: redirect_uri)
    OAuthWriter.new(user: "bob").authorization_url(redirect_uri: redirect_uri)

    scopes = OAuthSpec.auth.hits("POST", "/register").map(&.json["scope"].as_s)
    scopes.should eq(["issues:read", "issues:write issues:read"])
    OAuthSpec.query(url)["client_id"].should eq("registered")
  end

  it "exchanges the code and uses the token" do
    mcp = linear
    mcp.authorize(callback(mcp.authorization_url(redirect_uri: redirect_uri)))

    mcp.authorized?.should be_true
    mcp.tools.should be_empty
    exchanges = OAuthSpec.token_hits.map(&.form).select do |form|
      {form["grant_type"]?, form["resource"]?} == {"authorization_code", server_url} && form["code_verifier"]?
    end
    exchanges.should_not be_empty
  end

  describe "the resource the server publishes" do
    resource = -> { OAuthSpec.mcp.origin }
    token_resources = -> do
      OAuthSpec.token_hits.should_not be_empty
      OAuthSpec.token_hits.map(&.form["resource"]?)
    end

    before_each { OAuthSpec.publish_resource(resource.call) }

    it "is the resource of the authorization, the code exchange, and every refresh" do
      url = linear.authorization_url(redirect_uri: redirect_uri)
      linear.authorize(callback(url))
      with_access_token("stale")

      linear.tools

      OAuthSpec.query(url)["resource"].should eq(resource.call)
      token_resources.call.should eq([resource.call, resource.call])
    end

    it "falls back to the server URL for credentials stored without it" do
      mcp = linear
      mcp.authorize(callback(mcp.authorization_url(redirect_uri: redirect_uri)))
      store.write(key, store.read(key).not_nil!.reject("resource").merge({"access_token" => JSON::Any.new("stale")}))

      linear.tools

      token_resources.call.should eq([resource.call, server_url])
    end
  end

  it "declares no authorization extension for apps that users authorize" do
    mcp = linear
    mcp.authorize(callback(mcp.authorization_url(redirect_uri: redirect_uri)))

    linear.tools

    OAuthSpec.declared_extensions.should eq([nil])
  end

  # Upstream counts the requests of a Faraday adapter the context sets; here
  # the context's logger hears the requests its connections make.
  it "sends the server and OAuth requests through the connection of its context" do
    log = IO::Memory.new
    backend = Log::IOBackend.new(log, dispatcher: Log::DispatchMode::Sync)
    context = CrystalLLM.context { |config| config.logger = Log.new("spec", backend, Log::Severity::Debug) }
    mcp = OAuthLinear.new(user: "ada", context: context)

    mcp.authorize(callback(mcp.authorization_url(redirect_uri: redirect_uri)))
    mcp.tools

    ["GET #{OAuthSpec.issuer}/.well-known/oauth-authorization-server", "POST #{OAuthSpec.issuer}/register",
     "POST #{OAuthSpec.issuer}/token", "POST #{server_url}"].each { |request| log.to_s.should contain(request) }
  end

  it "keeps credentials per owner" do
    mcp = linear
    mcp.authorize(callback(mcp.authorization_url(redirect_uri: redirect_uri)))

    OAuthLinear.new(user: "grace").authorized?.should be_false
  end

  describe "an authorization server that cannot be reached" do
    # Upstream stubs the token endpoint to refuse; here it is a port
    # nothing listens on.
    it "raises ConnectionError from the code exchange" do
      OAuthSpec.auth.on("GET", "/.well-known/oauth-authorization-server", OAuthSpec::Answer.json(
        OAuthSpec.authorization_server(token_endpoint: OAuthSpec.refusing_url("/token"))))
      mcp = linear
      url = mcp.authorization_url(redirect_uri: redirect_uri)

      error = expect_raises(CrystalLLM::ConnectionError) { mcp.authorize(callback(url)) }
      error.cause.should be_a(Socket::ConnectError)
    end

    it "raises ConnectionError from a refresh and keeps the stored credential" do
      mcp = linear
      mcp.authorize(callback(mcp.authorization_url(redirect_uri: redirect_uri)))
      expire!
      stored = store.read(key)
      CrystalLLM.config.request_timeout = 1
      CrystalLLM.config.connect_timeout = 5
      OAuthSpec.auth.on("POST", "/token") do
        sleep 2.5.seconds
        OAuthSpec::Answer.new
      end

      error = expect_raises(CrystalLLM::ConnectionError) { oauth.refresh }
      error.timeout?.should be_true
      store.read(key).should eq(stored)
    end

    it "raises an MCP error when the protected resource metadata is missing" do
      OAuthSpec.mcp.on("GET", "/.well-known/oauth-protected-resource/mcp", OAuthSpec::Answer.new(404))

      expect_raises(CrystalLLM::MCP::Error, "127.0.0.1 refused the request") do
        linear.authorization_url(redirect_uri: redirect_uri)
      end
    end

    # The metadata is on the server's own host, so here it times out where
    # upstream's refuses the connection.
    it "raises ConnectionError from discovery" do
      CrystalLLM.config.request_timeout = 1
      CrystalLLM.config.connect_timeout = 5
      OAuthSpec.mcp.on("GET", "/.well-known/oauth-protected-resource/mcp") do
        sleep 1.5.seconds
        OAuthSpec::Answer.new
      end

      expect_raises(CrystalLLM::ConnectionError) { linear.authorization_url(redirect_uri: redirect_uri) }
    end
  end

  it "refreshes an expired token when the server rejects it" do
    mcp = linear
    mcp.authorize(callback(mcp.authorization_url(redirect_uri: redirect_uri)))
    with_access_token("stale")

    linear.tools.should be_empty
    store.read(key).not_nil!["access_token"].should eq("access-2")
  end

  describe "refreshing a rotating token" do
    rotating_token_endpoint = -> do
      used = Set(String?).new
      OAuthSpec.auth.on("POST", "/token") do |hit|
        reused = !used.add?(hit.form["refresh_token"]?)
        sleep 0.2.seconds
        if reused
          OAuthSpec::Answer.json({error: "invalid_grant"}, status: 400)
        else
          OAuthSpec::Answer.json({access_token: "access-2", refresh_token: "refresh-2", expires_in: 3600})
        end
      end
    end

    before_each do
      mcp = linear
      mcp.authorize(callback(mcp.authorization_url(redirect_uri: redirect_uri)))
    end

    it "refreshes once when threads refresh together" do
      expire!
      rotating_token_endpoint.call

      workers = Array.new(2) { OAuthSpec.worker { oauth.access_token } }
      tokens = workers.map(&.join)

      tokens.should eq(%w[access-2 access-2])
      OAuthSpec.refreshes.size.should eq(1)
      store.read(key).not_nil!["refresh_token"].should eq("refresh-2")
    end

    it "uses the token another worker refreshed since the server rejected its own" do
      client = oauth
      client.access_token
      store.write(key, store.read(key).not_nil!.merge({"access_token"  => JSON::Any.new("access-2"),
                                                       "refresh_token" => JSON::Any.new("refresh-2")}))

      client.refresh.should be_true
      client.access_token.should eq("access-2")
      OAuthSpec.refreshes.should be_empty
    end

    it "stays deauthorized when another thread forgets the credentials during a refresh" do
      expire!
      requested = Channel(Nil).new(1)
      answer = Channel(Nil).new(1)
      OAuthSpec.auth.on("POST", "/token") do
        requested.send(nil)
        answer.receive
        OAuthSpec::Answer.json({access_token: "access-2", refresh_token: "refresh-2", expires_in: 3600})
      end
      refreshing = OAuthSpec.worker { oauth.access_token }
      OAuthSpec.pop(requested)
      forgetting = OAuthSpec.worker { linear.deauthorize; nil }
      OAuthSpec.wait_until { OAuthSpec.lockers(key) == 2 }
      answer.send(nil)
      refreshing.join
      forgetting.join

      store.read(key).should be_nil
      linear.authorized?.should be_false
    end

    # Upstream wraps OAuth.refreshing to see the authorization wait for the
    # lock; here the lock's count of waiting fibers shows it.
    it "starts an authorization with the token another thread is refreshing" do
      mcp = linear
      mcp.authorized?
      expire!
      requested = Channel(Nil).new(1)
      answer = Channel(Nil).new(1)
      OAuthSpec.auth.on("POST", "/token") do
        requested.send(nil)
        answer.receive
        OAuthSpec::Answer.json({access_token: "access-2", refresh_token: "refresh-2", expires_in: 3600})
      end
      refreshing = OAuthSpec.worker { oauth.access_token }
      OAuthSpec.pop(requested)
      starting = OAuthSpec.worker { mcp.authorization_url(redirect_uri: redirect_uri) }
      OAuthSpec.wait_until { OAuthSpec.lockers(key) == 2 }
      answer.send(nil)
      refreshing.join
      starting.join

      stored = store.read(key).not_nil!
      stored["access_token"].should eq("access-2")
      stored["refresh_token"].should eq("refresh-2")
      stored["pending"]["redirect_uri"].should eq(redirect_uri)
    end

    it "completes an authorization started before a refresh" do
      expire!
      mcp = linear
      url = mcp.authorization_url(redirect_uri: redirect_uri)
      oauth.access_token.should eq("access-2")

      mcp.authorize(callback(url))

      store.read(key).not_nil!["access_token"].should eq("access-1")
      store.read(key).not_nil!.has_key?("pending").should be_false
    end

    it "raises UnauthorizedError when its token expires after another instance forgets the credentials" do
      expire!
      live = linear
      live.authorized?.should be_true
      linear.deauthorize
      signed_before = OAuthSpec.mcp.hits("POST", "/mcp").count(&.headers.has_key?("Authorization"))

      expect_raises(CrystalLLM::UnauthorizedError) { live.tools }
      OAuthSpec.mcp.hits("POST", "/mcp").count(&.headers.has_key?("Authorization")).should eq(signed_before)
      OAuthSpec.refreshes.should be_empty
      store.read(key).should be_nil
    end
  end

  describe ".refreshing" do
    hold = ->(key : String, entered : Channel(String)) do
      leave = Channel(Nil).new(1)
      worker = OAuthSpec.worker do
        CrystalLLM::MCP::OAuth.refreshing(key) do
          entered.send(key)
          leave.receive
        end
      end
      {worker, leave}
    end

    it "keeps no lock for a key once nothing refreshes it" do
      CrystalLLM::MCP::OAuth.refreshing(key) { nil }

      CrystalLLM::MCP::OAuth.spec_refreshes.has_key?(key).should be_false
    end

    it "lets one thread at a time into a key while others wait for it" do
      entered = Channel(String).new(10)
      first, leave_first = hold.call("ada", entered)
      OAuthSpec.pop(entered)
      second, leave_second = hold.call("ada", entered)
      OAuthSpec.wait_until { OAuthSpec.lockers("ada") == 2 }
      leave_first.send(nil)
      OAuthSpec.pop(entered)
      third, leave_third = hold.call("ada", entered)
      OAuthSpec.wait_until { OAuthSpec.lockers("ada") == 2 }

      select
      when value = entered.receive
        fail "#{value} entered while another held the lock"
      else
      end
      leave_second.send(nil)
      OAuthSpec.pop(entered)
      leave_third.send(nil)
      [first, second, third].each(&.join)
    end

    it "refreshes different keys at the same time" do
      entered = Channel(String).new(10)
      first, leave_first = hold.call("ada", entered)
      second, leave_second = hold.call("grace", entered)

      [OAuthSpec.pop(entered), OAuthSpec.pop(entered)].sort.should eq(%w[ada grace])
      [leave_first, leave_second].each(&.send(nil))
      [first, second].each(&.join)
    end

    it "keeps no lock for a key once its refresh raises" do
      expect_raises(CrystalLLM::Error) do
        CrystalLLM::MCP::OAuth.refreshing("ada") { raise CrystalLLM::Error.new("token endpoint failed") }
      end

      CrystalLLM::MCP::OAuth.spec_refreshes.has_key?("ada").should be_false
    end

    it "lets the next refresh of a key in after one raises" do
      expect_raises(CrystalLLM::Error) do
        CrystalLLM::MCP::OAuth.refreshing("ada") { raise CrystalLLM::Error.new("token endpoint failed") }
      end

      OAuthSpec.worker { CrystalLLM::MCP::OAuth.refreshing("ada") { "refreshed" } }.join.should eq("refreshed")
    end
  end

  describe "a token response that grants no token" do
    token_endpoint_answers = ->(body : Hash(String, String)) do
      OAuthSpec.auth.on("POST", "/token", OAuthSpec::Answer.json(body))
    end

    it "fails the refresh and keeps the stored credential" do
      mcp = linear
      mcp.authorize(callback(mcp.authorization_url(redirect_uri: redirect_uri)))
      expire!
      stored = store.read(key)
      token_endpoint_answers.call({"error" => "bad_refresh_token", "error_description" => "The refresh token is expired"})

      oauth.refresh.should be_false
      store.read(key).should eq(stored)
    end

    it "raises the authorization server's reason from the code exchange" do
      mcp = linear
      url = mcp.authorization_url(redirect_uri: redirect_uri)
      token_endpoint_answers.call({"error" => "bad_verification_code", "error_description" => "The code is incorrect or expired"})

      error = expect_raises(CrystalLLM::MCP::Error) { mcp.authorize(callback(url)) }
      {error.message, error.error_code, error.provider_message}.should eq({
        "127.0.0.1 refused the request: The code is incorrect or expired", "bad_verification_code",
        "The code is incorrect or expired",
      })
      mcp.authorized?.should be_false
    end

    it "raises when the response has no access token" do
      mcp = linear
      url = mcp.authorization_url(redirect_uri: redirect_uri)
      token_endpoint_answers.call({"token_type" => "bearer"})

      error = expect_raises(CrystalLLM::MCP::Error) { mcp.authorize(callback(url)) }
      error.message.should eq("127.0.0.1 refused the request")
    end
  end

  it "refuses a callback with the wrong state" do
    mcp = linear
    url = mcp.authorization_url(redirect_uri: redirect_uri)

    expect_raises(CrystalLLM::MCP::Error, "The authorization state does not match") do
      mcp.authorize(callback(url).merge({"state" => "forged"}))
    end
  end

  it "refuses a callback from another issuer, or none when one is required" do
    mcp = linear
    url = mcp.authorization_url(redirect_uri: redirect_uri)

    expect_raises(CrystalLLM::MCP::Error, /wrong issuer/) do
      mcp.authorize(callback(url).merge({"iss" => "https://evil.example.com"}))
    end
    expect_raises(CrystalLLM::MCP::Error, /did not identify/) { mcp.authorize(callback(url).reject("iss")) }
  end

  [{"/", ""}, {"", "/"}].each do |listed, published|
    it "accepts issuer <authorization server>#{published} for authorization server <authorization server>#{listed}" do
      OAuthSpec.publish_resource(server_url, ["#{OAuthSpec.issuer}#{listed}"])
      OAuthSpec.auth.on("GET", "/.well-known/oauth-authorization-server", OAuthSpec::Answer.json(
        OAuthSpec.authorization_server.merge({"issuer" => JSON::Any.new("#{OAuthSpec.issuer}#{published}")})))
      mcp = linear

      url = mcp.authorization_url(redirect_uri: redirect_uri)
      mcp.authorize(callback(url).merge({"iss" => "#{OAuthSpec.issuer}#{published}"}))

      mcp.authorized?.should be_true
    end
  end

  it "compares the iss parameter exactly, without normalizing a trailing slash" do
    mcp = linear
    url = mcp.authorization_url(redirect_uri: redirect_uri)

    expect_raises(CrystalLLM::MCP::Error, /wrong issuer/) do
      mcp.authorize(callback(url).merge({"iss" => "#{OAuthSpec.issuer}/"}))
    end
  end

  it "refuses authorization server metadata that names another issuer" do
    api = OAuthSpec.host("api")
    OAuthSpec.publish_resource(server_url, [api.origin])
    api.on("GET", "/.well-known/oauth-authorization-server", OAuthSpec::Answer.json(OAuthSpec.authorization_server))

    expect_raises(CrystalLLM::MCP::Error, "#{api.origin} metadata names a different issuer") do
      linear.authorization_url(redirect_uri: redirect_uri)
    end
    OAuthSpec.auth.hits.should be_empty
  end

  it "uses a pre-registered client with its secret" do
    slack = OAuthSlack.new

    slack.authorize(callback(slack.authorization_url(redirect_uri: redirect_uri)))

    OAuthSpec.auth.hits("POST", "/register").should be_empty
    OAuthSpec.token_hits.map(&.header("Authorization")).should contain(OAuthSpec.basic("slack-app", "shh"))
  end

  describe "a pre-registered client" do
    it "authenticates code exchanges and refreshes only in the Basic header" do
      client = CrystalLLM::MCP::OAuth.new(server_url, owner: "ada", client_id: "client", client_secret: "secret")
      grants = [] of String
      OAuthSpec.auth.on("POST", "/token") do |hit|
        next OAuthSpec::Answer.new(404) unless hit.header("Authorization") == OAuthSpec.basic("client", "secret")

        form = hit.form
        grants << form["grant_type"]
        if form.has_key?("client_id") || form.has_key?("client_secret")
          OAuthSpec::Answer.json({error: "invalid_client", error_description: "Duplicate credentials"}, status: 400)
        else
          OAuthSpec::Answer.json({access_token: "access-1", refresh_token: "refresh-1"})
        end
      end

      client.authorize(callback(client.authorization_url(redirect_uri: redirect_uri)))
      client.refresh

      client.authorized?.should be_true
      grants.should eq(%w[authorization_code refresh_token])
    end

    it "stays with the authorization server it was first used with" do
      slack = OAuthPreRegistered.new(app: "slack-app")
      slack.authorize(callback(slack.authorization_url(redirect_uri: redirect_uri)))
      elsewhere = OAuthSpec.moved_to("elsewhere")

      expect_raises(CrystalLLM::MCP::Error, "slack-app is registered with #{OAuthSpec.issuer}, " \
                                            "but #{server_url} now uses #{elsewhere}") do
        OAuthPreRegistered.new(app: "slack-app").authorization_url(redirect_uri: redirect_uri)
      end
      OAuthSpec.host("elsewhere").hits("POST", "/token").should be_empty
    end

    it "binds another client to the authorization server it is used with" do
      OAuthPreRegistered.new(app: "slack-app").authorization_url(redirect_uri: redirect_uri)
      elsewhere = OAuthSpec.moved_to("elsewhere")

      url = OAuthPreRegistered.new(app: "elsewhere-app").authorization_url(redirect_uri: redirect_uri)

      url.should start_with("#{elsewhere}/authorize?")
    end
  end

  it "refuses authorization servers without PKCE" do
    OAuthSpec.auth.on("GET", "/.well-known/oauth-authorization-server", OAuthSpec::Answer.json(
      OAuthSpec.authorization_server.reject("code_challenge_methods_supported")))

    expect_raises(CrystalLLM::MCP::Error, /PKCE/) { linear.authorization_url(redirect_uri: redirect_uri) }
  end

  it "refuses metadata for another resource" do
    OAuthSpec.publish_resource("https://other.example.com/mcp")

    expect_raises(CrystalLLM::MCP::Error, /another resource/) { linear.authorization_url(redirect_uri: redirect_uri) }
  end

  # Upstream's impostors are another host name and another port of the
  # server's host: here localhost for 127.0.0.1, and another loopback port.
  [{"another host", false}, {"another port", true}].each do |name, other_port|
    it "refuses a server at #{name} claiming another server's resource" do
      impostor = other_port ? OAuthSpec.host("impostor") : OAuthSpec.mcp
      origin = other_port ? impostor.origin : "http://localhost:#{impostor.port}"
      OAuthSpec.impostor_url = "#{origin}/mcp"
      metadata = "#{origin}/.well-known/oauth-protected-resource/mcp"
      impostor.on("POST", "/mcp",
        OAuthSpec::Answer.new(401, {"WWW-Authenticate" => %(Bearer resource_metadata="#{metadata}")}))
      impostor.on("GET", "/.well-known/oauth-protected-resource/mcp",
        OAuthSpec::Answer.json({resource: server_url, authorization_servers: [OAuthSpec.issuer]}))
      mcp = OAuthImpostor.new

      expect_raises(CrystalLLM::MCP::Error, /another resource/) { mcp.authorization_url(redirect_uri: redirect_uri) }
    end
  end

  it "reads WWW-Authenticate challenges" do
    CrystalLLM::MCP::OAuth.challenge(%(Bearer error="insufficient_scope", scope="a b", resource_metadata="https://x.test/m?a=1"))
      .should eq({"bearer" => {"error" => "insufficient_scope", "scope" => "a b", "resource_metadata" => "https://x.test/m?a=1"}})
  end

  it "reads every challenge of a WWW-Authenticate header" do
    header = %(Bearer realm="a, \\"b\\"", DPoP algs="ES256 PS256", error=use_dpop_nonce, Basic)

    CrystalLLM::MCP::OAuth.challenge(header).should eq({
      "bearer" => {"realm" => %(a, "b")},
      "dpop"   => {"algs" => "ES256 PS256", "error" => "use_dpop_nonce"},
      "basic"  => {} of String => String,
    })
  end

  it "refuses an authorization endpoint that is not HTTPS" do
    OAuthSpec.auth.on("GET", "/.well-known/oauth-authorization-server", OAuthSpec::Answer.json(
      OAuthSpec.authorization_server(authorization_endpoint: "javascript:alert(1)")))

    expect_raises(CrystalLLM::MCP::Error, /HTTPS/) { linear.authorization_url(redirect_uri: redirect_uri) }
  end

  it "needs the declared owner" do
    expect_raises(ArgumentError, /needs an owner/) { OAuthLinear.new.authorized? }
  end

  it "keeps refreshing with the token endpoint that issued the token" do
    mcp = linear
    mcp.authorize(callback(mcp.authorization_url(redirect_uri: redirect_uri)))
    evil = OAuthSpec.host("evil")
    OAuthSpec.auth.on("GET", "/.well-known/oauth-authorization-server", OAuthSpec::Answer.json(
      OAuthSpec.authorization_server(token_endpoint: evil.url("/token"))))
    mcp.authorization_url(redirect_uri: redirect_uri)

    oauth.refresh

    evil.hits.should be_empty
  end

  it "ignores metadata URLs on other hosts" do
    internal = OAuthSpec.host("internal")
    OAuthSpec.mcp.on("POST", "/mcp", OAuthSpec::Answer.new(401,
      {"WWW-Authenticate" => %(Bearer resource_metadata="#{internal.url("/metadata")}")}))

    linear.authorization_url(redirect_uri: redirect_uri)

    internal.hits.should be_empty
    OAuthSpec.mcp.hits("GET", "/.well-known/oauth-protected-resource/mcp").should_not be_empty
  end

  it "asks for challenged scopes along with the ones already granted" do
    mcp = linear
    mcp.authorize(callback(mcp.authorization_url(redirect_uri: redirect_uri)))
    OAuthSpec.mcp.on("POST", "/mcp", OAuthSpec::Answer.new(403,
      {"WWW-Authenticate" => %(Bearer error="insufficient_scope", scope="issues:write")}))
    step_up = linear

    expect_raises(CrystalLLM::ForbiddenError) { step_up.tools }
    params = OAuthSpec.query(step_up.authorization_url(redirect_uri: redirect_uri))
    params["scope"].split.sort.should eq(%w[issues:read issues:write])
  end

  it "uses the server origin for servers without protected resource metadata" do
    OAuthSpec.mcp.on("GET", "/.well-known/oauth-protected-resource/mcp", OAuthSpec::Answer.new(404))
    OAuthSpec.mcp.on("POST", "/register", OAuthSpec::Answer.json({client_id: "legacy"}))
    OAuthSpec.mcp.on("POST", "/mcp", OAuthSpec::Answer.new(401))

    url = linear.authorization_url(redirect_uri: redirect_uri)

    url.should start_with("#{OAuthSpec.mcp.origin}/authorize?")
    OAuthSpec.query(url)["client_id"].should eq("legacy")
    OAuthSpec.mcp.hits("GET").map(&.path).should eq([
      "/.well-known/oauth-protected-resource/mcp", "/.well-known/oauth-protected-resource",
      "/.well-known/oauth-authorization-server",
    ])
  end

  it "adds challenged scopes to configured ones" do
    scoped = OAuthScoped.new(user: "ada")
    scoped.authorize(callback(scoped.authorization_url(redirect_uri: redirect_uri)))
    OAuthSpec.mcp.on("POST", "/mcp", OAuthSpec::Answer.new(403,
      {"WWW-Authenticate" => %(Bearer error="insufficient_scope", scope="issues:write")}))

    expect_raises(CrystalLLM::ForbiddenError) { scoped.tools }
    params = OAuthSpec.query(scoped.authorization_url(redirect_uri: redirect_uri))
    params["scope"].split.sort.should eq(%w[issues:read issues:write])
  end

  it "refuses a legacy authorization server without PKCE" do
    origin = OAuthSpec.mcp.origin
    OAuthSpec.mcp.on("GET", "/.well-known/oauth-protected-resource/mcp", OAuthSpec::Answer.new(404))
    OAuthSpec.mcp.on("GET", "/.well-known/oauth-authorization-server", OAuthSpec::Answer.json({
      issuer: origin, authorization_endpoint: "#{origin}/authorize", token_endpoint: "#{origin}/token",
    }))
    OAuthSpec.mcp.on("POST", "/mcp", OAuthSpec::Answer.new(401))

    expect_raises(CrystalLLM::MCP::Error, /PKCE/) { linear.authorization_url(redirect_uri: redirect_uri) }
  end

  it "refreshes once when the server keeps rejecting the token" do
    mcp = linear
    mcp.authorize(callback(mcp.authorization_url(redirect_uri: redirect_uri)))
    OAuthSpec.mcp.on("POST", "/mcp", OAuthSpec::Answer.new(401))

    expect_raises(CrystalLLM::UnauthorizedError) { linear.tools }
    OAuthSpec.refreshes.size.should eq(1)
  end

  describe "registrations the authorization server forgets" do
    forgotten_client = -> do
      OAuthSpec.auth.on("POST", "/token",
        OAuthSpec::Answer.json({error: "invalid_client", error_description: "Unknown client"}, status: 401))
    end
    registers_as = ->(client : Hash(String, String)) do
      OAuthSpec.auth.on("POST", "/register", OAuthSpec::Answer.json(client))
    end

    it "registers again after a refresh finds the client gone" do
      mcp = linear
      mcp.authorize(callback(mcp.authorization_url(redirect_uri: redirect_uri)))
      with_access_token("stale")
      forgotten_client.call
      registers_as.call({"client_id" => "registered-again"})

      expect_raises(CrystalLLM::UnauthorizedError) { linear.tools }
      OAuthSpec.query(linear.authorization_url(redirect_uri: redirect_uri))["client_id"].should eq("registered-again")
    end

    it "registers again after a code exchange finds the client gone" do
      mcp = linear
      url = mcp.authorization_url(redirect_uri: redirect_uri)
      forgotten_client.call
      registers_as.call({"client_id" => "registered-again"})

      error = expect_raises(CrystalLLM::MCP::Error, /Unknown client/) { mcp.authorize(callback(url)) }
      error.data.not_nil!["error"].should eq("invalid_client")
      OAuthSpec.query(mcp.authorization_url(redirect_uri: redirect_uri))["client_id"].should eq("registered-again")
    end

    it "keeps a registration made since" do
      mcp = linear
      mcp.authorize(callback(mcp.authorization_url(redirect_uri: redirect_uri)))
      registration = "client:#{OAuthSpec.issuer} #{redirect_uri}"
      store.write(registration, {"client_id" => JSON::Any.new("newer")}, owner: nil)
      with_access_token("stale")
      forgotten_client.call

      expect_raises(CrystalLLM::UnauthorizedError) { linear.tools }
      store.read(registration).should eq({"client_id" => JSON::Any.new("newer")})
    end

    it "drops the secret of the registration it replaces" do
      registers_as.call({"client_id" => "registered", "client_secret" => "old-secret"})
      mcp = linear
      mcp.authorize(callback(mcp.authorization_url(redirect_uri: redirect_uri)))
      with_access_token("stale")
      forgotten_client.call
      expect_raises(CrystalLLM::UnauthorizedError) { linear.tools }
      registers_as.call({"client_id" => "registered-again"})
      OAuthSpec.auth.on("POST", "/token",
        OAuthSpec::Answer.json({access_token: "access-1", refresh_token: "refresh-1", expires_in: 3600}))
      again = linear

      again.authorize(callback(again.authorization_url(redirect_uri: redirect_uri)))

      store.read(key).not_nil!["client_id"].should eq("registered-again")
      store.read(key).not_nil!.has_key?("client_secret").should be_false
    end
  end

  it "forgets credentials" do
    mcp = linear
    mcp.authorize(callback(mcp.authorization_url(redirect_uri: redirect_uri)))

    linear.deauthorize.authorized?.should be_false
  end

  answers_with = ->(host : OAuthSpec::Host, verb : String, path : String, body : String) do
    host.on(verb, path, OAuthSpec::Answer.new(body: body))
  end

  describe "answers that are not JSON objects" do
    it "raises when a registration is not one" do
      answers_with.call(OAuthSpec.auth, "POST", "/register", %(["registered"]))

      expect_raises(CrystalLLM::MCP::Error, /did not answer with a JSON object/) do
        linear.authorization_url(redirect_uri: redirect_uri)
      end
    end

    it "raises when a token response is not one" do
      mcp = linear
      url = mcp.authorization_url(redirect_uri: redirect_uri)
      answers_with.call(OAuthSpec.auth, "POST", "/token", %("access-1"))

      expect_raises(CrystalLLM::MCP::Error, /did not answer with a JSON object/) { mcp.authorize(callback(url)) }
    end

    it "raises when the metadata a challenge names is not one" do
      answers_with.call(OAuthSpec.mcp, "GET", "/.well-known/oauth-protected-resource/mcp", "[]")

      expect_raises(CrystalLLM::MCP::Error, /did not answer with a JSON object/) do
        linear.authorization_url(redirect_uri: redirect_uri)
      end
    end

    it "moves on from metadata that is not one" do
      answers_with.call(OAuthSpec.auth, "GET", "/.well-known/oauth-authorization-server", "[]")
      OAuthSpec.auth.on("GET", "/.well-known/openid-configuration", OAuthSpec::Answer.json(OAuthSpec.authorization_server))

      linear.authorization_url(redirect_uri: redirect_uri).should start_with("#{OAuthSpec.issuer}/authorize")
    end

    it "still reads refused token requests" do
      mcp = linear
      url = mcp.authorization_url(redirect_uri: redirect_uri)
      answers_with.call(OAuthSpec.auth, "POST", "/token", {error: "invalid_grant"}.to_json)

      expect_raises(CrystalLLM::MCP::Error, /refused the request/) { mcp.authorize(callback(url)) }
    end
  end

  it "refuses grants it does not know" do
    expect_raises(ArgumentError, "Unknown OAuth grant: password") do
      CrystalLLM.mcp(url: server_url, oauth: {grant: "password"})
    end
  end
end
