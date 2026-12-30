# ported from spec/ruby_llm/mcp/oauth_spec.rb @ ruby_llm 2.3.0
#
# The grants that need no user to authorize, and the client assertions of
# apps that users do: the client credentials grant, the JWT bearer grant,
# and enterprise-managed authorization. Test keys are generated here.
require "../spec_helper"
require "../support/oauth_helpers"

# Upstream passes keys and secrets to `oauth` from a let; here they are
# inputs the class reads.
class OAuthReports < CrystalLLM::MCP
  url { OAuthSpec.server_url }
  inputs reports_secret : String, reports_key : String
  oauth grant: :client_credentials, client_id: "reports", client_secret: :reports_secret, private_key: :reports_key
end

class OAuthSignedSlack < CrystalLLM::MCP
  url { OAuthSpec.server_url }
  inputs slack_key : String
  oauth client_id: "slack-app", private_key: :slack_key
end

class OAuthWorkload < CrystalLLM::MCP
  url { OAuthSpec.server_url }
  oauth assertion: "workload-jwt"
end

class OAuthRotatingWorkload < CrystalLLM::MCP
  url { OAuthSpec.server_url }
  oauth assertion: -> { OAuthSpec.assertions.shift }
end

class OAuthWiki < CrystalLLM::MCP
  url { OAuthSpec.server_url }
  inputs user : String
  oauth owner: :user, client_id: "wiki-app", client_secret: "wiki-secret",
    identity_provider: {issuer: -> { OAuthSpec.host("idp").origin }, client_id: "sso-app", client_secret: "sso-secret",
                        id_token: -> { "id-token-for-#{user}" }}
end

module OAuthSpec
  class_property assertions = [] of String
end

# A PKCS #8 PEM of *key*, as Ruby's `private_to_pem` writes it.
private def pkcs8(key : OpenSSL::PKey::EC | OpenSSL::PKey::RSA) : String
  io = IO::Memory.new
  key.to_pem(io, nil, nil)
  io.to_s
end

private def reports(*, secret : String? = nil, key : String? = nil) : OAuthReports
  OAuthReports.new(reports_secret: secret, reports_key: key)
end

private def app_key : String
  "@#{OAuthSpec.server_url}"
end

private def expire_app_token! : Nil
  store = OAuthSpec.store
  store.write(app_key, store.read(app_key).not_nil!.merge({"expires_at" => JSON::Any.new(0_i64)}))
end

describe CrystalLLM::MCP::OAuth do
  before_each { OAuthSpec.setup }

  describe "the client credentials grant" do
    it "opens a fresh listener after disconnecting even when both authorizations have no user grant id" do
      mcp = reports(secret: "shh")
      client = mcp.spec_client
      client.spec_listen = OAuthSpec.acknowledging { nil }

      begin
        2.times { mcp.listen(resources: ["file:///status"]) }
        mcp.deauthorize
        mcp.listen(resources: ["file:///status"])

        client.spec_listens.should eq(2)
      ensure
        mcp.close
      end
    end

    it "uses fresh client credentials already obtained by another worker" do
      OAuthSpec.auth.on("POST", "/token") do
        OAuthSpec::Answer.json({access_token: "access-#{OAuthSpec.token_hits.size}", expires_in: 3600})
      end
      none = CrystalLLM::MCP::OAuth::Challenge.new
      first = reports(secret: "shh").spec_oauth
      second = reports(secret: "shh").spec_oauth
      first.recover(none).should eq("token")
      second.access_token.should eq("access-1")
      first.recover(none).should eq("token")
      second.recover(none).should eq("token")
      second.access_token.should eq("access-2")
      OAuthSpec.token_hits.size.should eq(2)
    end

    it "keeps the acquired access token even when the caller only asks whether to retry" do
      oauth = reports(secret: "shh").spec_oauth
      oauth.recover(CrystalLLM::MCP::OAuth.challenge(OAuthSpec.challenge)).should eq("token")
      oauth.access_token.should eq("access-1")
      OAuthSpec.token_form["grant_type"].should eq("client_credentials")
    end

    it "requests a token when the server asks for one, authenticating with the secret" do
      reports(secret: "shh").tools.should be_empty

      form = OAuthSpec.token_form
      {"grant_type" => "client_credentials", "resource" => OAuthSpec.server_url, "scope" => "issues:read"}
        .each { |name, value| form[name]?.should eq(value) }
      OAuthSpec.token_hits.first.header("Authorization").should eq(OAuthSpec.basic("reports", "shh"))
      OAuthSpec.auth.hits("POST", "/register").should be_empty
    end

    it "form-encodes the client credentials before sending them as Basic authentication" do
      reports(secret: "p:ss%word").tools

      OAuthSpec.token_hits.first.header("Authorization").should eq(OAuthSpec.basic("reports", "p%3Ass%25word"))
    end

    it "declares the client credentials extension with every request" do
      reports(secret: "shh").tools

      OAuthSpec.declared_extensions.should eq([JSON.parse(%({"io.modelcontextprotocol/oauth-client-credentials": {}}))])
    end

    it "signs an assertion for the issuer with a private key instead of a secret" do
      key = OpenSSL::PKey::EC.generate("P-256")

      reports(key: pkcs8(key)).tools

      form = OAuthSpec.token_form
      header, claims = OAuthSpec.verified(form["client_assertion"], key)
      form["client_assertion_type"].should eq("urn:ietf:params:oauth:client-assertion-type:jwt-bearer")
      form.has_key?("client_id").should be_false
      form.has_key?("client_secret").should be_false
      header.should eq(JSON.parse(%({"typ": "client-authentication+jwt", "alg": "ES256"})))
      {"iss" => "reports", "sub" => "reports", "aud" => OAuthSpec.issuer}.each { |name, value| claims[name].should eq(value) }
      (claims["exp"].as_i64 - claims["iat"].as_i64).should eq(60)
    end

    it "signs with an RSA key in an algorithm the authorization server accepts" do
      key = OpenSSL::PKey::RSA.new(2048)
      OAuthSpec.auth.on("GET", "/.well-known/oauth-authorization-server", OAuthSpec::Answer.json(
        OAuthSpec.authorization_server(token_endpoint_auth_signing_alg_values_supported: %w[RS256 ES256])))

      reports(key: key.to_pem).tools

      OAuthSpec.verified(OAuthSpec.token_form["client_assertion"], key)[0]["alg"].should eq("RS256")
    end

    it "requests a new token before the old one expires" do
      reports(secret: "shh").tools
      expire_app_token!

      reports(secret: "shh").tools

      OAuthSpec.token_hits.count { |hit| hit.form["grant_type"]? == "client_credentials" }.should eq(2)
    end

    it "raises the authorization server's reason after asking once" do
      OAuthSpec.auth.on("POST", "/token",
        OAuthSpec::Answer.json({error: "invalid_client", error_description: "Unknown client"}, status: 401))

      expect_raises(CrystalLLM::UnauthorizedError, "127.0.0.1 refused the request: Unknown client") do
        reports(secret: "wrong").tools
      end
      OAuthSpec.token_hits.size.should eq(1)
    end

    it "has no authorization for a user to complete" do
      expect_raises(CrystalLLM::ConfigurationError, "The client_credentials grant needs no authorization") do
        reports(secret: "shh").authorization_url(redirect_uri: OAuthSpec::REDIRECT_URI)
      end
    end

    it "signs the code exchange of an app that users authorize" do
      key = OpenSSL::PKey::EC.generate("P-256")
      slack = OAuthSignedSlack.new(slack_key: key.to_pem)

      slack.authorize(OAuthSpec.callback(slack.authorization_url(redirect_uri: OAuthSpec::REDIRECT_URI)))

      form = OAuthSpec.token_form
      form["grant_type"].should eq("authorization_code")
      claims = OAuthSpec.verified(form["client_assertion"], key)[1]
      {claims["iss"], claims["sub"]}.should eq({"slack-app", "slack-app"})
    end
  end

  describe "the JWT bearer grant" do
    it "presents the workload's assertion when the server asks for a token" do
      OAuthWorkload.new.tools.should be_empty

      OAuthSpec.token_form.should eq({
        "grant_type" => "urn:ietf:params:oauth:grant-type:jwt-bearer", "assertion" => "workload-jwt",
        "resource" => OAuthSpec.server_url, "scope" => "issues:read",
      })
      OAuthSpec.token_hits.compact_map(&.header("Authorization")).should be_empty
    end

    it "reads the assertion again for every token" do
      assertions = [] of String?
      OAuthSpec.auth.on("POST", "/token") do |hit|
        assertions << hit.form["assertion"]?
        OAuthSpec::Answer.json({access_token: "access-1", expires_in: 3600})
      end
      OAuthSpec.assertions = %w[first second]

      OAuthRotatingWorkload.new.tools
      expire_app_token!
      OAuthRotatingWorkload.new.tools

      assertions.should eq(%w[first second])
    end

    it "keeps the assertion from an authorization server the server moves to" do
      OAuthWorkload.new.tools
      OAuthSpec.store.delete(app_key)
      elsewhere = OAuthSpec.moved_to("elsewhere")

      expect_raises(CrystalLLM::UnauthorizedError, "The workload is registered with #{OAuthSpec.issuer}, " \
                                                   "but #{OAuthSpec.server_url} now uses #{elsewhere}") do
        OAuthWorkload.new.tools
      end
      OAuthSpec.host("elsewhere").hits("POST", "/token").should be_empty
    end
  end

  describe "enterprise-managed authorization" do
    idp = -> { OAuthSpec.host("idp") }
    issues_grant = ->(type : String) do
      idp.call.on("POST", "/token",
        OAuthSpec::Answer.json({issued_token_type: type, access_token: "id-jag", token_type: "N_A"}))
    end

    before_each do
      provider = idp.call
      provider.on("GET", "/.well-known/openid-configuration", OAuthSpec::Answer.json({
        issuer: provider.origin, token_endpoint: provider.url("/token"),
        token_endpoint_auth_methods_supported: ["client_secret_post"],
      }))
      issues_grant.call("urn:ietf:params:oauth:token-type:id-jag")
    end

    it "exchanges the user's ID token for a grant the authorization server accepts" do
      OAuthWiki.new(user: "ada").tools.should be_empty

      exchanges = idp.call.hits("POST", "/token")
      exchanges.size.should eq(1)
      exchanges.first.form.should eq({
        "grant_type" => "urn:ietf:params:oauth:grant-type:token-exchange",
        "requested_token_type" => "urn:ietf:params:oauth:token-type:id-jag", "audience" => OAuthSpec.issuer,
        "resource" => OAuthSpec.server_url, "scope" => "issues:read", "subject_token" => "id-token-for-ada",
        "subject_token_type" => "urn:ietf:params:oauth:token-type:id_token", "client_id" => "sso-app",
        "client_secret" => "sso-secret",
      })
      OAuthSpec.token_form.should eq({
        "grant_type" => "urn:ietf:params:oauth:grant-type:jwt-bearer", "assertion" => "id-jag",
        "resource" => OAuthSpec.server_url, "scope" => "issues:read",
      })
      OAuthSpec.token_hits.first.header("Authorization").should eq(OAuthSpec.basic("wiki-app", "wiki-secret"))
    end

    it "declares the enterprise-managed authorization extension with every request" do
      OAuthWiki.new(user: "ada").tools

      OAuthSpec.declared_extensions.should eq([JSON.parse(%({"io.modelcontextprotocol/enterprise-managed-authorization": {}}))])
    end

    it "forwards nothing the identity provider issues but an identity assertion grant" do
      issues_grant.call("urn:ietf:params:oauth:token-type:access_token")

      expect_raises(CrystalLLM::UnauthorizedError, "#{idp.call.origin} did not issue an identity assertion grant") do
        OAuthWiki.new(user: "ada").tools
      end
      OAuthSpec.token_hits.should be_empty
    end

    it "raises the identity provider's refusal" do
      idp.call.on("POST", "/token",
        OAuthSpec::Answer.json({error: "invalid_grant", error_description: "The ID token expired"}, status: 400))

      expect_raises(CrystalLLM::UnauthorizedError, "127.0.0.1 refused the request: The ID token expired") do
        OAuthWiki.new(user: "ada").tools
      end
    end
  end
end
