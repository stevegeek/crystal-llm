# ported from spec/ruby_llm/mcp/oauth_spec.rb @ ruby_llm 2.3.0
#
# Servers that require DPoP (RFC 9449). Proofs are verified with the public
# key their header carries.
require "../spec_helper"
require "../support/oauth_helpers"

class OAuthDPoPReports < CrystalLLM::MCP
  url { OAuthSpec.server_url }
  oauth grant: :client_credentials, client_id: "reports", client_secret: "shh"
end

private def linear : OAuthLinear
  OAuthLinear.new(user: "ada")
end

private def authorize! : Nil
  mcp = linear
  mcp.authorize(OAuthSpec.callback(mcp.authorization_url(redirect_uri: OAuthSpec::REDIRECT_URI)))
end

private def dpop_challenge : String
  %(DPoP resource_metadata="#{OAuthSpec.metadata_url}")
end

# The server: it takes DPoP-bound access tokens with a proof, with *nonce*
# in it when given, and supplies the nonce *supplies* with its answers.
private def requires_dpop(nonce : String? = nil, supplies : String? = nil, challenge : String = dpop_challenge) : Nil
  OAuthSpec.mcp.on("POST", "/mcp") do |hit|
    proof = hit.header("DPoP")
    if proof.nil? || !hit.header("Authorization").to_s.starts_with?("DPoP access-")
      OAuthSpec::Answer.new(401, {"WWW-Authenticate" => challenge})
    elsif nonce && OAuthSpec.proved(proof)[1]["nonce"]? != nonce
      OAuthSpec::Answer.new(401, {"WWW-Authenticate" => %(DPoP error="use_dpop_nonce"), "DPoP-Nonce" => nonce})
    else
      OAuthSpec.mcp_answer(hit, supplies ? {"DPoP-Nonce" => supplies} : {} of String => String)
    end
  end
end

# A server from before 2026-07-28 that keeps a session.
private def keeps_sessions : Nil
  OAuthSpec.mcp.on("POST", "/mcp") do |hit|
    next OAuthSpec::Answer.new(401, {"WWW-Authenticate" => dpop_challenge}) unless hit.header("Authorization").to_s.starts_with?("DPoP access-")

    message = hit.json
    method = message["method"]?.try(&.as_s?)
    next OAuthSpec::Answer.new(404) if method == "server/discover"
    next OAuthSpec::Answer.new(202) unless message["id"]?

    result = if method == "initialize"
               {protocolVersion: "2025-06-18", capabilities: {tools: {listChanged: true}}}.to_json
             else
               {tools: [] of String}.to_json
             end
    OAuthSpec::Answer.json({"jsonrpc" => "2.0", "id" => message["id"], "result" => JSON.parse(result)},
      headers: {"Mcp-Session-Id" => "session-1"})
  end
end

private def proofs_sent_to(host : OAuthSpec::Host, path : String) : Array({JSON::Any, JSON::Any})
  hits = host.hits("POST", path)
  hits.should_not be_empty
  hits.compact_map(&.header("DPoP")).map { |proof| OAuthSpec.proved(proof) }
end

private def token_proofs : Array({JSON::Any, JSON::Any})
  proofs_sent_to(OAuthSpec.auth, "/token")
end

private def server_proofs : Array({JSON::Any, JSON::Any})
  proofs_sent_to(OAuthSpec.mcp, "/mcp")
end

describe "CrystalLLM::MCP::OAuth with servers that require DPoP" do
  before_each do
    OAuthSpec.setup
    requires_dpop
    OAuthSpec.auth.on("POST", "/token") do |hit|
      refreshing = hit.form["grant_type"]? == "refresh_token"
      OAuthSpec::Answer.json({access_token: refreshing ? "access-2" : "access-1", refresh_token: "refresh-1",
                              expires_in: 3600, token_type: hit.header("DPoP") ? "DPoP" : "Bearer"})
    end
  end

  it "binds tokens to a key kept with the credentials and proves possession of it on every request" do
    authorize!
    linear.tools

    token_header, token_claims = token_proofs.first
    token_header["typ"].should eq("dpop+jwt")
    token_header["alg"].should eq("ES256")
    token_header["jwk"].as_h.keys.sort.should eq(%w[crv kty x y])
    token_claims["htm"].should eq("POST")
    token_claims["htu"].should eq(OAuthSpec.auth.url("/token"))
    token_claims.as_h.has_key?("ath").should be_false
    token_claims.as_h.has_key?("nonce").should be_false
    requests = server_proofs
    requests.size.should eq(2)
    requests.map { |header, _| header["jwk"] }.uniq.should eq([token_header["jwk"]])
    ath = Base64.urlsafe_encode(Digest::SHA256.digest("access-1"), padding: false)
    requests.each do |_, claims|
      {claims["htm"], claims["htu"], claims["ath"]}.should eq({"POST", OAuthSpec.server_url, ath})
    end
    requests.map { |_, claims| claims["jti"] }.uniq.size.should eq(2)
    stored = OAuthSpec.store.read(OAuthSpec.key).not_nil!
    stored["token_type"].should eq("DPoP")
    stored["dpop_key"].as_s.should start_with("-----BEGIN PRIVATE KEY-----")
  end

  it "refreshes with a proof from the same key" do
    authorize!
    store = OAuthSpec.store
    store.write(OAuthSpec.key, store.read(OAuthSpec.key).not_nil!.merge({"expires_at" => JSON::Any.new(0_i64)}))

    linear.tools

    exchange, refresh = token_proofs.map(&.[0])
    refresh["jwk"].should eq(exchange["jwk"])
    OAuthSpec.mcp.hits("POST", "/mcp").count(&.header("Authorization").==("DPoP access-2")).should eq(2)
  end

  it "retries a token request with the authorization server's nonce" do
    requests = 0
    OAuthSpec.auth.on("POST", "/token") do
      if (requests += 1) == 1
        next OAuthSpec::Answer.json({error: "use_dpop_nonce"}, status: 400, headers: {"DPoP-Nonce" => "as-nonce"})
      end

      OAuthSpec::Answer.json({access_token: "access-1", token_type: "DPoP", expires_in: 3600})
    end

    authorize!

    token_proofs.map { |_, claims| claims["nonce"]? }.should eq([nil, "as-nonce"])
    linear.authorized?.should be_true
  end

  it "never retries a nonce challenge under a different account after a nonrenewable token expires" do
    OAuthSpec.hold_clock
    OAuthSpec.issues("access-1", expires_in: 30, token_type: "DPoP")
    authorize!
    mcp = linear
    signer = linear.spec_oauth
    params = OAuthSpec.callback(signer.authorization_url(redirect_uri: OAuthSpec::REDIRECT_URI,
      challenge: {"dpop" => {} of String => String}))
    OAuthSpec.issues("access-2", token_type: "DPoP")
    OAuthSpec.mcp.on("POST", "/mcp") do |hit|
      if hit.header("Authorization") == "DPoP access-1"
        signer.authorize(params)
        OAuthSpec.advance(31)
      end
      OAuthSpec::Answer.new(401, {"WWW-Authenticate" => %(DPoP error="use_dpop_nonce"), "DPoP-Nonce" => "nonce"})
    end

    error = expect_raises(CrystalLLM::UnauthorizedError) { mcp.tools }
    error.response.not_nil!.status.should eq(401)
    OAuthSpec.mcp.hits("POST", "/mcp").count { |hit| hit.header("Authorization") == "DPoP access-2" }.should eq(0)
    mcp.spec_oauth.access_token.should eq("access-2")
  end

  it "retries a request with the server's nonce" do
    authorize!
    requires_dpop(nonce: "rs-nonce")

    linear.tools.should be_empty

    server_proofs.map { |_, claims| claims["nonce"]? }.should eq([nil, "rs-nonce", "rs-nonce"])
  end

  it "proves possession with the HTTP method of each request" do
    keeps_sessions
    authorize!
    streams = Channel(String?).new(10)
    OAuthSpec.mcp.on("GET", "/mcp") do |hit|
      streams.send(hit.header("DPoP"))
      OAuthSpec::Answer.new(405)
    end
    OAuthSpec.mcp.on("DELETE", "/mcp", OAuthSpec::Answer.new(204))

    mcp = linear
    mcp.listen
    stream = OAuthSpec.pop(streams)
    mcp.close

    server_proofs.each { |_, claims| claims["htm"].should eq("POST") }
    stream_claims = OAuthSpec.proved(stream.not_nil!)[1]
    {stream_claims["htm"], stream_claims["htu"]}.should eq({"GET", OAuthSpec.server_url})
    ended = OAuthSpec.mcp.hits("DELETE", "/mcp").compact_map(&.header("DPoP"))
    ended.map { |proof| OAuthSpec.proved(proof)[1]["htm"] }.should eq(["DELETE"])
  end

  it "signs the next proof with the nonce the server sends with a response" do
    authorize!
    requires_dpop(supplies: "rs-nonce")

    linear.tools

    server_proofs.map { |_, claims| claims["nonce"]? }.should eq([nil, "rs-nonce"])
  end

  it "gets a token for the app's first request, then retries it with the server's nonce" do
    requires_dpop(nonce: "rs-nonce")

    OAuthDPoPReports.new.tools.should be_empty

    server_proofs.map { |_, claims| claims["nonce"]? }.should eq([nil, "rs-nonce", "rs-nonce"])
  end

  it "binds tokens the app requests for itself when the metadata requires it" do
    requires_dpop(challenge: %(Bearer resource_metadata="#{OAuthSpec.metadata_url}"))
    OAuthSpec.publish_resource(OAuthSpec.server_url, dpop_bound_access_tokens_required: true)

    OAuthDPoPReports.new.tools.should be_empty

    token_proofs.size.should eq(1)
    server_proofs.size.should eq(2)
  end

  it "keeps bearer tokens for servers that also accept them" do
    challenge = %(Bearer resource_metadata="#{OAuthSpec.metadata_url}", DPoP algs="ES256")
    OAuthSpec.mcp.on("POST", "/mcp", OAuthSpec::Answer.new(401, {"WWW-Authenticate" => challenge}))

    authorize!

    OAuthSpec.token_hits.compact_map(&.header("DPoP")).should be_empty
  end
end
