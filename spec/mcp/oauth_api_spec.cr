# ported from spec/ruby_llm/mcp/oauth_spec.rb @ ruby_llm 2.2.3
#
# What the Crystal port adds around the upstream examples: the credential
# store interface, the callback checks and token expiry upstream covers in
# passing, client ID metadata documents, OAuth.extensions, and the forms
# `MCP#authorize` takes.
require "../spec_helper"
require "../support/oauth_helpers"

# A store that keeps what it was asked, as an application's would.
class OAuthRecordingStore < CrystalLLM::MCP::OAuth::CredentialStore
  getter writes = [] of {String, String?}
  getter synchronized = [] of String

  def initialize
    @data = {} of String => Hash(String, JSON::Any)
  end

  def read(key : String) : Hash(String, JSON::Any)?
    @data[key]?
  end

  def write(key : String, data : Hash(String, JSON::Any), *, owner : String? = nil) : Nil
    @writes << {key, owner}
    @data[key] = data
    nil
  end

  def delete(key : String) : Nil
    @data.delete(key)
    nil
  end

  def synchronize(key : String, & : -> T) : T forall T
    @synchronized << key
    yield
  end
end

private def redirect_uri : String
  OAuthSpec::REDIRECT_URI
end

private def linear : OAuthLinear
  OAuthLinear.new(user: "ada")
end

private def authorize! : Nil
  mcp = linear
  mcp.authorize(OAuthSpec.callback(mcp.authorization_url(redirect_uri: redirect_uri)))
end

private def expires_in(seconds : Int) : Nil
  store = OAuthSpec.store
  store.write(OAuthSpec.key, store.read(OAuthSpec.key).not_nil!.merge({
    "expires_at" => JSON::Any.new(Time.utc.to_unix + seconds),
  }))
end

describe CrystalLLM::MCP::OAuth do
  before_each { OAuthSpec.setup }

  describe "credential stores" do
    it "keeps, replaces, and forgets credentials in memory" do
      store = CrystalLLM::MCP::OAuth::MemoryStore.new
      store.write("ada@x", {"access_token" => JSON::Any.new("a")}, owner: "ada")
      store.read("ada@x").should eq({"access_token" => JSON::Any.new("a")})
      store.write("ada@x", {"access_token" => JSON::Any.new("b")})
      store.read("ada@x").should eq({"access_token" => JSON::Any.new("b")})
      store.synchronize("ada@x") { "locked" }.should eq("locked")

      store.delete("ada@x")

      store.read("ada@x").should be_nil
    end

    it "keeps credentials in a store of the application's, keyed by owner, under its lock" do
      store = OAuthRecordingStore.new
      CrystalLLM.config.mcp_credential_store = store

      authorize!
      linear.tools

      store.writes.should contain({OAuthSpec.key, "ada"})
      store.writes.should contain({"client:#{OAuthSpec.issuer} #{redirect_uri}", nil})
      store.synchronized.uniq.should eq([OAuthSpec.key])
      store.read(OAuthSpec.key).not_nil!["access_token"].should eq("access-1")
    end

    it "keeps credentials in memory for the process without a configured store" do
      CrystalLLM.config.mcp_credential_store = nil

      authorize!

      CrystalLLM::MCP::OAuth.memory_store.read(OAuthSpec.key).not_nil!["access_token"].should eq("access-1")
      linear.authorized?.should be_true
      linear.deauthorize
      CrystalLLM::MCP::OAuth.memory_store.read(OAuthSpec.key).should be_nil
    end
  end

  describe "the callback" do
    it "raises the authorization server's error" do
      mcp = linear
      url = mcp.authorization_url(redirect_uri: redirect_uri)

      error = expect_raises(CrystalLLM::MCP::Error, "Authorization failed: The user declined") do
        mcp.authorize(OAuthSpec.callback(url).merge({"error" => "access_denied", "error_description" => "The user declined"}))
      end
      error.error_code.should eq("access_denied")
      OAuthSpec.token_hits.should be_empty
    end

    it "refuses an authorization that expired" do
      mcp = linear
      url = mcp.authorization_url(redirect_uri: redirect_uri)
      store = OAuthSpec.store
      stored = store.read(OAuthSpec.key).not_nil!
      pending = stored["pending"].as_h.merge({"expires_at" => JSON::Any.new(Time.utc.to_unix - 1)})
      store.write(OAuthSpec.key, stored.merge({"pending" => JSON::Any.new(pending)}))

      expect_raises(CrystalLLM::MCP::Error, "The authorization expired; start again") do
        mcp.authorize(OAuthSpec.callback(url))
      end
    end

    it "takes the callback parameters as URI::Params, a NamedTuple, or keywords" do
      3.times do |form|
        OAuthSpec.setup
        mcp = linear
        params = OAuthSpec.callback(mcp.authorization_url(redirect_uri: redirect_uri))
        case form
        when 0 then mcp.authorize(URI::Params.parse(URI::Params.encode(params)))
        when 1 then mcp.authorize({code: params["code"], state: params["state"], iss: params["iss"]})
        else        mcp.authorize(code: params["code"], state: params["state"], iss: params["iss"])
        end
        mcp.authorized?.should be_true
      end
    end
  end

  describe "tokens" do
    it "refreshes a token that expires within REFRESH_EARLY seconds before using it" do
      authorize!
      expires_in(CrystalLLM::MCP::OAuth::Grant::REFRESH_EARLY - 1)

      CrystalLLM::MCP::OAuth.new(OAuthSpec.server_url, owner: "ada").access_token.should eq("access-2")
    end

    it "uses a token that expires later" do
      authorize!
      expires_in(CrystalLLM::MCP::OAuth::Grant::REFRESH_EARLY + 30)

      CrystalLLM::MCP::OAuth.new(OAuthSpec.server_url, owner: "ada").access_token.should eq("access-1")
      OAuthSpec.refreshes.should be_empty
    end

    it "authorizes requests with a bearer token" do
      authorize!

      CrystalLLM::MCP::OAuth.new(OAuthSpec.server_url, owner: "ada").authorization_headers
        .should eq({"Authorization" => "Bearer access-1"})
      CrystalLLM::MCP::OAuth.new(OAuthSpec.server_url, owner: "grace").authorization_headers.should be_empty
    end

    it "raises InsufficientScopeError with the scopes the server asks for" do
      authorize!
      OAuthSpec.mcp.on("POST", "/mcp", OAuthSpec::Answer.new(403,
        {"WWW-Authenticate" => %(Bearer error="insufficient_scope", scope="issues:write")}))

      error = expect_raises(CrystalLLM::MCP::InsufficientScopeError) { linear.tools }
      error.scopes.should eq(["issues:write"])
    end
  end

  it "presents its client ID metadata document to servers that accept one" do
    CrystalLLM.config.mcp_client_id = "https://app.example.com/oauth/client.json"
    OAuthSpec.auth.on("GET", "/.well-known/oauth-authorization-server", OAuthSpec::Answer.json(
      OAuthSpec.authorization_server(client_id_metadata_document_supported: true)))

    url = linear.authorization_url(redirect_uri: redirect_uri)

    OAuthSpec.query(url)["client_id"].should eq("https://app.example.com/oauth/client.json")
    OAuthSpec.auth.hits("POST", "/register").should be_empty
  end

  it "registers servers that accept no client ID metadata document" do
    CrystalLLM.config.mcp_client_id = "https://app.example.com/oauth/client.json"

    OAuthSpec.query(linear.authorization_url(redirect_uri: redirect_uri))["client_id"].should eq("registered")
  end

  it "registers loopback redirect URIs as a native application" do
    linear.authorization_url(redirect_uri: "http://127.0.0.1:8123/callback")

    OAuthSpec.auth.hits("POST", "/register").first.json["application_type"].should eq("native")
  end

  describe "DPoP proofs" do
    it "carry the nonce each origin supplied, and only to that origin" do
      key = CrystalLLM::MCP::OAuth::Key.generate
      proofs = CrystalLLM::MCP::OAuth::Proofs.new
      proofs.remember("https://auth.example.com/token", "as-nonce")
      proofs.remember("https://mcp.example.com/mcp", nil)

      authorization = OAuthSpec.proved(proofs.sign(key.to_pem, "https://auth.example.com/other?query#part"))[1]
      server = OAuthSpec.proved(proofs.sign(key.to_pem, "https://mcp.example.com/mcp", verb: "GET"))[1]

      authorization["nonce"].should eq("as-nonce")
      authorization["htu"].should eq("https://auth.example.com/other")
      server.as_h.has_key?("nonce").should be_false
      server["htm"].should eq("GET")
    end
  end

  describe "keys" do
    it "signs with the algorithm of its curve" do
      key = OpenSSL::PKey::EC.generate("P-384")
      signer = CrystalLLM::MCP::OAuth::Key.new(key.to_pem)

      signer.algorithm.should eq("ES384")
      signer.jwk["crv"].should eq("P-384")
      signer.to_pem.should start_with("-----BEGIN PRIVATE KEY-----")
    end

    it "prefers an RSA algorithm the authorization server lists" do
      signer = CrystalLLM::MCP::OAuth::Key.new(OpenSSL::PKey::RSA.new(2048))

      signer.algorithm.should eq("RS256")
      signer.algorithm(%w[ES256 RS512]).should eq("RS512")
    end

    it "refuses what is not an RSA or EC key" do
      expect_raises(ArgumentError, /must be RSA or EC keys/) { CrystalLLM::MCP::OAuth::Key.new("not a key") }
    end
  end

  it "declares the extensions of the grants it uses" do
    CrystalLLM::MCP::OAuth.extensions(nil).should be_empty
    CrystalLLM::MCP::OAuth.extensions(OAuthLinear.settings.oauth).should be_empty
    CrystalLLM::MCP::OAuth.extensions(CrystalLLM::MCP::OAuthSettings.new(grant: :client_credentials))
      .should eq({"io.modelcontextprotocol/oauth-client-credentials" => JSON::Any.new({} of String => JSON::Any)})
  end

  it "reads no challenge from a missing header" do
    CrystalLLM::MCP::OAuth.challenge(nil).should be_empty
  end

  it "authorizes an MCP that CrystalLLM.mcp defines" do
    mcp = CrystalLLM.mcp(url: OAuthSpec.server_url, oauth: {owner: "ada"})

    mcp.authorize(OAuthSpec.callback(mcp.authorization_url(redirect_uri: redirect_uri)))

    mcp.authorized?.should be_true
    mcp.tools.should be_empty
    linear.authorized?.should be_true
  end

  it "refuses OAuth calls for an MCP without oauth" do
    expect_raises(CrystalLLM::ConfigurationError, /does not use OAuth/) do
      CrystalLLM.mcp(url: OAuthSpec.server_url).authorized?
    end
  end
end
