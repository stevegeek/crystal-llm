# ported from spec/ruby_llm/mcp/oauth_spec.rb @ ruby_llm 2.3.0
#
# Grants that no refresh token renews, and the sessions of older servers that
# belong to one sign-in: "an authorization code grant without a refresh token"
# upstream. Time.now stubs hold `OAuthSpec.clock`; a stub that raises
# CancelledError cancels the call around it (`OAuthSpec.stoppable`).
#
# Not ported: "preserves a rejection when an adapter supplies a status without
# headers", since a response always has headers and there is one adapter.
require "../spec_helper"
require "../support/oauth_helpers"

# A server whose sign-in discovery needs routing headers, and whose others
# read credentials.
class OAuthRouted < CrystalLLM::MCP
  url { OAuthSpec.server_url }
  inputs user : String
  oauth owner: :user
  header "Authorization", "Bearer static"
  header "X-Api-Key", "static"
  header("X-Credential") { raise "do not resolve credentials for discovery" }
  header("x-WorkSpace") { "office" }
  header "X-MCP-Readonly", "true"
end

# Raises before the request after `OAuthSpec.interrupt = true`.
class OAuthInterrupted < CrystalLLM::MCP
  url { OAuthSpec.server_url }
  inputs user : String
  oauth owner: :user
  header("X-Trace") { OAuthSpec.trace }
end

module OAuthSpec
  class_property? interrupt = false

  def self.trace : String
    if interrupt?
      self.interrupt = false
      raise "cleanup interrupted"
    end
    "trace"
  end
end

private alias Message = CrystalLLM::MCP::Transport::Message
private alias Answer = OAuthSpec::Answer
private alias Hit = OAuthSpec::Hit

private def linear : OAuthLinear
  OAuthLinear.new(user: "ada")
end

private def redirect_uri : String
  OAuthSpec::REDIRECT_URI
end

private def server_url : String
  OAuthSpec.server_url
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

private def message(id : Int?, method : String, params = nil) : Message
  built = {"jsonrpc" => JSON::Any.new("2.0"), "method" => JSON::Any.new(method)}
  built["id"] = JSON::Any.new(id.to_i64) if id
  built["params"] = JSON.parse(params.to_json) if params
  built
end

private def params(value) : Message
  JSON.parse(value.to_json).as_h
end

private def result(hit : Hit, value, status : Int32 = 200, headers = {} of String => String) : Answer
  Answer.json({"jsonrpc" => "2.0", "id" => hit.json["id"]?, "result" => value}, status: status, headers: headers)
end

private def progress
  {method: "notifications/progress", params: {progress: 1}}
end

private def quiet : Proc(Message, Nil)
  Proc(Message, Nil).new { |_message| nil }
end

private def posts : Array(Hit)
  OAuthSpec.mcp.hits("POST", "/mcp")
end

private def posts(method : String) : Array(Hit)
  posts.select { |hit| hit.json["method"]? == method }
end

private def rejection(scheme : String = "bearer", error : String = "invalid_token") : CrystalLLM::MCP::OAuth::Challenge
  {scheme => {"error" => error}}
end

private def challenge : CrystalLLM::MCP::OAuth::Challenge
  CrystalLLM::MCP::OAuth.challenge(OAuthSpec.challenge)
end

private def sign_in(access : String, *, expires_in : Int32? = nil, refresh_token : String? = nil) : Nil
  OAuthSpec.issues(access, expires_in: expires_in, refresh_token: refresh_token)
  signer = linear
  signer.authorize(callback(signer.authorization_url(redirect_uri: redirect_uri)))
end

# Signs in again through *oauth*, as another account.
private def switch(oauth : CrystalLLM::MCP::OAuth, access : String) : Nil
  OAuthSpec.issues(access)
  oauth.authorize(callback(oauth.authorization_url(redirect_uri: redirect_uri)))
end

# A client in the session of a server that predates 2026-07-28, signed in as
# the first account, and what the server hears once `record` starts.
private class Handoff
  getter mcp : CrystalLLM::MCP
  getter client : CrystalLLM::MCP::Client
  getter sent = [] of {String, String?, String?}

  # What answers a method instead, unrecorded.
  getter overrides = {} of String => Proc(Hit, Answer?)

  # What runs before the account changes during a tools/call.
  property calling : Proc(Nil)? = nil

  def initialize(@mcp = linear, *, refresh_token : String? = nil)
    OAuthSpec.hold_clock
    sign_in("access-1", expires_in: 120, refresh_token: refresh_token)
    OAuthSpec.mcp.on("POST", "/mcp") { |hit| overridden(hit) || first(hit) }
    @client = @mcp.spec_client
    @client.server
  end

  def on(method : String, &answer : Hit -> Answer?) : Nil
    @overrides[method] = answer
  end

  private def overridden(hit : Hit) : Answer?
    @overrides[hit.json["method"]?.try(&.as_s?)]?.try(&.call(hit))
  end

  private def first(hit : Hit) : Answer
    case hit.json["method"]?
    when "initialize"      then result(hit, {protocolVersion: "2025-06-18"}, headers: {"Mcp-Session-Id" => "session"})
    when "server/discover" then Answer.new(404)
    when "tools/call"
      OAuthSpec.advance(121)
      OAuthSpec.stopped = true
      Answer.new(200, body: "{}")
    else Answer.new(202)
    end
  end

  def record : Array({String, String?, String?})
    OAuthSpec.mcp.on("DELETE", "/mcp") do |hit|
      @sent << {"DELETE", hit.header("Mcp-Session-Id"), hit.header("Authorization")}
      Answer.new(204)
    end
    OAuthSpec.mcp.on("POST", "/mcp") { |hit| overridden(hit) || recorded(hit) }
    @sent
  end

  private def recorded(hit : Hit) : Answer
    rpc = hit.json
    method = rpc["method"].as_s
    token = hit.header("Authorization")
    @sent << {method, hit.header("Mcp-Session-Id"), token}
    case method
    when "initialize"
      result(hit, {protocolVersion: "2025-11-25"}, headers: {"Mcp-Session-Id" => "session-#{token.to_s[-1]}"})
    when "tools/list"
      change_sign_in if @sent.size == 1
      paged = CrystalLLM::Support::JSONValue.dig?(rpc, "params", "cursor").nil?
      result(hit, {"tools" => [] of String, "nextCursor" => paged ? "next" : nil})
    when "tools/call"
      @calling.try(&.call)
      change_sign_in
      OAuthSpec.stopped = true
      Answer.new(200, body: "{}")
    else
      rpc["id"]? ? result(hit, {} of String => String) : Answer.new(202)
    end
  end

  def switch_account(access : String) : Nil
    switch(@mcp.spec_oauth, access)
  end

  def change_sign_in : Nil
    switch_account("access-2")
    @client.request("ping")
  end

  # Answers `initialize` with *session* and *result*, or *error*, noting it.
  def initializes(session : String?, value = nil, *, error = nil, status : Int32 = 200, note : Bool = false) : Nil
    on("initialize") do |hit|
      @sent << {"open", nil, hit.header("Authorization")} if note
      body = {"jsonrpc" => JSON::Any.new("2.0"), "id" => hit.json["id"]}
      body["result"] = JSON.parse(value.to_json) if value
      body["error"] = JSON.parse(error.to_json) if error
      Answer.json(body, status: status, headers: session ? {"Mcp-Session-Id" => session} : {} of String => String)
    end
  end

  def streams(&answer : Hit -> Answer) : Nil
    OAuthSpec.mcp.on("GET", "/mcp", &answer)
  end

  def listens : Array(Hit)
    OAuthSpec.mcp.hits("GET", "/mcp")
  end

  def deletions : Array({String, String?, String?})
    @sent.select { |record| record[0] == "DELETE" }
  end
end

private def updated
  {method: "notifications/resources/updated", params: {uri: "file:///a"}}
end

private def subscribing(uri : String) : Message
  {"resourceSubscriptions" => JSON::Any.new([JSON::Any.new(uri)])}
end

private EMPTY_STREAM = Answer.new(200, {"Content-Type" => "text/event-stream"})

describe "CrystalLLM::MCP::OAuth without a refresh token" do
  before_each { OAuthSpec.setup }

  it "reads a valid grant from the store once across requests" do
    sign_in("access-1")
    counting = OAuthSpec::CountingStore.new(store)
    CrystalLLM.config.mcp_credential_store = counting
    mcp = linear
    oauth = mcp.spec_oauth
    mcp.authorized?.should be_true
    oauth.access_token.should eq("access-1")
    counting.reads.should eq([key])
  end

  it "declines refresh before a sign-in has even started" do
    linear.spec_oauth.refresh.should be_false
    OAuthSpec.token_hits.should be_empty
  end

  it "does not try to renew a pending sign-in" do
    counting = OAuthSpec::CountingStore.new(store)
    CrystalLLM.config.mcp_credential_store = counting
    mcp = linear
    mcp.authorization_url(redirect_uri: redirect_uri)
    counting.reads.clear
    mcp.spec_oauth.refresh.should be_false
    counting.reads.should be_empty
  end

  {"2026-07-28" => "POST", "2025-06-18" => "GET"}.each do |version, method|
    it "keeps the original authorization when #{version} reconnects an interrupted event stream" do
      sign_in("access-1")
      mcp = linear
      http = mcp.spec_http
      sent = [] of String?
      answer = ->(hit : Hit) do
        sent << hit.header("Authorization")
        OAuthSpec.stream({jsonrpc: "2.0", id: hit.verb == "GET" ? 1 : hit.json["id"], result: {} of String => String})
      end
      OAuthSpec.mcp.on("POST", "/mcp") do |hit|
        next answer.call(hit) unless sent.empty?

        sent << hit.header("Authorization")
        switch(mcp.spec_oauth, "access-2")
        OAuthSpec.stream(progress, id: "evt", retry: 1)
      end
      OAuthSpec.mcp.on("GET", "/mcp", &answer) if method == "GET"

      http.request(message(1, "tools/list"), version: version, &quiet)
      sent.should eq(["Bearer access-1", "Bearer access-1"])
      mcp.spec_oauth.access_token.should eq("access-2")
    end
  end

  it "starts a subscription with the current grant even without a preceding request" do
    sign_in("access-1")
    linear.spec_http.listen(message(1, "subscriptions/listen", {notifications: {} of String => String}),
      version: "2026-07-28", &quiet)
    posts("subscriptions/listen").map(&.header("Authorization")).should eq(["Bearer access-1"])
  end

  it "continues to use a token through the last second of its lifetime" do
    OAuthSpec.hold_clock
    sign_in("access-1", expires_in: 1)
    mcp = linear
    oauth = mcp.spec_oauth
    oauth.access_token.should eq("access-1")
    mcp.authorized?.should be_true

    OAuthSpec.advance(1)
    mcp.authorized?.should be_false
    oauth.access_token.should be_nil
    expect_raises(CrystalLLM::UnauthorizedError) { oauth.authorization_headers }
    OAuthSpec.token_hits.size.should eq(1)
  end

  it "can start sign-in again using only a challenge after expiry, without presenting credentials" do
    sign_in("access-1", expires_in: 0)
    discovery = OAuthSpec.mcp.url("/resource-info")
    OAuthSpec.mcp.on("GET", "/resource-info",
      Answer.json({resource: server_url, authorization_servers: [OAuthSpec.issuer]}))
    received = [] of {JSON::Any?, String?, String?}
    OAuthSpec.mcp.on("POST", "/mcp") do |hit|
      received << {hit.json["method"]?, hit.header("Authorization"), hit.header("X-Api-Key")}
      next Answer.new(404) unless {hit.header("X-Workspace"), hit.header("X-Mcp-Readonly")} == {"office", "true"}

      Answer.new(401, {"WWW-Authenticate" => %(Bearer resource_metadata="#{discovery}")})
    end
    mcp = OAuthRouted.new(user: "ada")

    mcp.authorization_url(redirect_uri: redirect_uri).should start_with("#{OAuthSpec.issuer}/authorize?")
    received.should eq([{JSON::Any.new("server/discover"), nil, nil}])
    OAuthSpec.mcp.hits("GET", "/resource-info").size.should eq(1)
    mcp.authorized?.should be_false
  end

  it "never falls back to another authentication method when its token has expired" do
    sign_in("access-1", expires_in: 0)
    OAuthSpec.mcp.on("POST", "/mcp", Answer.new(401))
    sent = posts.size

    expect_raises(CrystalLLM::UnauthorizedError) { linear.tools }
    posts.size.should eq(sent)
  end

  describe "cleanup after a legacy request" do
    it "preserves cancellation when the grant expires before it can notify the server" do
      handoff = Handoff.new

      expect_raises(CrystalLLM::CancelledError, "stopped") do
        OAuthSpec.stoppable { handoff.client.request("tools/call", params({name: "slow"})) }
      end
      posts("notifications/cancelled").should be_empty
    end

    it "clears local state when the expired grant can no longer end its session" do
      handoff = Handoff.new
      OAuthSpec.advance(121)
      handoff.client.version.should eq("2025-06-18")

      handoff.mcp.close

      handoff.client.version.should be_nil
      OAuthSpec.mcp.hits("DELETE", "/mcp").should be_empty
    end

    it "starts a new session before using another account to make the next call" do
      handoff = Handoff.new
      sign_in("access-2")
      OAuthSpec.advance(121)
      handoff.on("ping") { |hit| result(hit, {} of String => String) }

      handoff.client.request("ping").should be_empty
      fresh = posts("initialize").select { |hit| hit.header("Authorization") == "Bearer access-2" }
      fresh.map(&.header("Mcp-Session-Id")).should eq([nil])
    end

    it "keeps the original sign-in for replies to a ping during a call" do
      handoff = Handoff.new
      handoff.on("tools/list") do |hit|
        switch(handoff.mcp.spec_oauth, "access-2")
        OAuthSpec.stream({jsonrpc: "2.0", method: "ping", id: 8},
          {jsonrpc: "2.0", id: hit.json["id"], result: {} of String => String})
      end

      handoff.client.request("tools/list").should be_empty
      replies = posts.select { |hit| hit.json["id"]? == 8 }
      replies.map(&.header("Authorization")).should eq(["Bearer access-1"])
    end

    it "keeps unauthenticated calls out of an established session" do
      handoff = Handoff.new
      sent = handoff.record

      expect_raises(CrystalLLM::UnauthorizedError) do
        handoff.client.request("ping", options: CrystalLLM::MCP::HTTP::Options.new)
      end
      sent.should be_empty
    end

    it "uses the current session on a direct request but never on a new handshake" do
      handoff = Handoff.new
      http = handoff.client.spec_http
      sent = handoff.record
      version = handoff.client.version

      http.request(message(1, "initialize"), version: version, &quiet)
      http.notify(message(nil, "notifications/initialized"), version: version)
      http.request(message(2, "ping"), version: version, &quiet)
      http.request(message(3, "initialize"), version: version, &quiet)

      sent.should eq([{"initialize", nil, "Bearer access-1"},
                      {"notifications/initialized", "session-1", "Bearer access-1"},
                      {"ping", "session-1", "Bearer access-1"},
                      {"initialize", nil, "Bearer access-1"}])
    end

    it "ends the idle old session under its own token and keeps the new one" do
      handoff = Handoff.new
      sent = handoff.record
      handoff.change_sign_in
      sent.should contain({"DELETE", "session", "Bearer access-1"})
      handoff.client.request("ping").should be_empty
      sent.last.should eq({"ping", "session-2", "Bearer access-2"})

      handoff.mcp.close

      handoff.deletions.should eq([{"DELETE", "session", "Bearer access-1"}, {"DELETE", "session-2", "Bearer access-2"}])
    end

    it "cancels work on the original session before deleting it" do
      handoff = Handoff.new
      sent = handoff.record

      expect_raises(CrystalLLM::CancelledError, "stopped") do
        OAuthSpec.stoppable { handoff.client.request("tools/call", params({name: "slow"})) }
      end
      posts("notifications/cancelled").map(&.header("Mcp-Protocol-Version")).should eq(["2025-06-18"])
      sent.last(2).should eq([{"notifications/cancelled", "session", "Bearer access-1"},
                              {"DELETE", "session", "Bearer access-1"}])
    end

    it "uses the last seconds of an old grant for cancellation and deletion" do
      handoff = Handoff.new(refresh_token: "refresh-1")
      sent = handoff.record
      handoff.calling = -> { OAuthSpec.advance(80) }

      expect_raises(CrystalLLM::CancelledError) do
        OAuthSpec.stoppable { handoff.client.request("tools/call", params({name: "slow"})) }
      end
      sent.last(2).should eq([{"notifications/cancelled", "session", "Bearer access-1"},
                              {"DELETE", "session", "Bearer access-1"}])
    end

    it "keeps the cancellation when refreshing for cleanup times out" do
      CrystalLLM.config.request_timeout = 1
      handoff = Handoff.new(refresh_token: "refresh-1")
      OAuthSpec.auth.on("POST", "/token") do
        sleep 1.5.seconds
        Answer.new
      end
      # Upstream closes the client from the stub, with the call still waiting;
      # so does this, in a fiber the answer does not wait for.
      handoff.on("tools/call") do |_hit|
        OAuthSpec.advance(121)
        OAuthSpec.stopped = true
        spawn { handoff.client.close }
        Answer.new(200, body: "{}")
      end

      expect_raises(CrystalLLM::CancelledError, "stopped") do
        OAuthSpec.stoppable { handoff.client.request("tools/call") }
      end
      OAuthSpec.mcp.hits("DELETE", "/mcp").should be_empty
    end

    it "only releases the refused allocation while the old account is using its session" do
      handoff = Handoff.new
      sent = handoff.record
      handoff.initializes("refused", {protocolVersion: "2099-01-01"})
      heard = [] of String?
      handoff.on("tools/call") do |hit|
        begin
          handoff.change_sign_in
        rescue error : CrystalLLM::MCP::Error
          heard << error.message
        end
        heard << sent.inspect
        handoff.overrides.delete("initialize")
        handoff.client.request("ping")
        heard << sent.last.inspect << handoff.deletions.size.to_s
        result(hit, {} of String => String)
      end

      handoff.client.request("tools/call", params({name: "slow"})).should be_empty

      heard.first.to_s.should match(/protocol version 2099/)
      heard[1..].should eq([[{"DELETE", "refused", "Bearer access-2"}].inspect,
                            {"ping", "session-2", "Bearer access-2"}.inspect, "1"])
      sent.last.should eq({"DELETE", "session", "Bearer access-1"})
    end

    it "cancels a new handshake without leaking the previous session to the new account" do
      handoff = Handoff.new
      sent = handoff.record
      handoff.on("initialize") do |_hit|
        OAuthSpec.stopped = true
        Answer.new(200, body: "{}")
      end

      expect_raises(CrystalLLM::CancelledError, "stopped") { OAuthSpec.stoppable { handoff.change_sign_in } }
      sent.should eq([{"notifications/cancelled", nil, "Bearer access-2"}])
      handoff.client.version.should eq("2025-06-18")
    end

    it "retains a listener and its metadata when the next initialized notification fails" do
      handoff = Handoff.new
      client = handoff.client
      original = client.request_options
      original_server = client.server
      sent = handoff.record
      handoff.on("notifications/initialized") do |hit|
        Answer.new(503) if hit.header("Mcp-Session-Id") == "session-2"
      end
      seen = [] of String?
      handoff.streams do |_hit|
        begin
          handoff.change_sign_in
        rescue error : CrystalLLM::MCP::Error
          seen << error.message
        end
        seen << client.version << client.server(original).same?(original_server).to_s
        client.request("ping", options: original)
        OAuthSpec.stream(updated)
      end
      heard = [] of String?

      client.listen(subscribing("file:///a")) { |event| heard << event["method"].as_s; nil }

      seen.first.to_s.should contain("503")
      seen[1..].should eq(["2025-06-18", "true"])
      heard.should eq([CrystalLLM::MCP::Client::ACKNOWLEDGED, "notifications/resources/updated"])
      sent.last(2).should eq([{"DELETE", "session-2", "Bearer access-2"}, {"ping", "session", "Bearer access-1"}])
      handoff.deletions.size.should eq(1)
    end

    # Upstream's DELETE stub raises; here a header block raises before the
    # DELETE that follows the handshake.
    it "keeps the adopted server if deleting the old session raises after adoption" do
      OAuthSpec.interrupt = false
      handoff = Handoff.new(OAuthInterrupted.new(user: "ada"))
      client = handoff.client
      sent = handoff.record
      handoff.streams { |_hit| EMPTY_STREAM }
      client.listen(subscribing("file:///private")) { nil }
      handoff.on("notifications/initialized") do |hit|
        sent << {"notifications/initialized", hit.header("Mcp-Session-Id"), hit.header("Authorization")}
        OAuthSpec.interrupt = true
        Answer.new(202)
      end

      expect_raises(Exception, "cleanup interrupted") { handoff.change_sign_in }
      client.version.should eq("2025-11-25")
      client.server.should eq({"protocolVersion" => JSON::Any.new("2025-11-25")})
      client.listen({"toolsListChanged" => JSON::Any.new(true)}) { nil }

      sent.map(&.first).should eq(%w[resources/subscribe ping initialize notifications/initialized ping])
      sent.last.should eq({"ping", "session-2", "Bearer access-2"})
    end

    it "ends a subscription when a different sign-in takes over its session" do
      handoff = Handoff.new
      sent = handoff.record
      handoff.streams do |hit|
        next Answer.new(405) unless hit.header("Mcp-Session-Id") == "session"

        handoff.change_sign_in
        EMPTY_STREAM
      end
      paused = 0
      handoff.mcp.spec_listener.spec_pause = ->(_error : Exception?) { paused += 1; nil }

      handoff.mcp.listen(resources: ["file:///private"], concurrency: false)

      paused.should eq(0)
      sent.select { |request| request[0] == "resources/subscribe" }
        .should eq([{"resources/subscribe", "session", "Bearer access-1"}])
      handoff.listens.size.should eq(1)
    end

    it "checks for a new sign-in again after waiting to reopen a stream" do
      handoff = Handoff.new
      sent = handoff.record
      handoff.streams { |_hit| handoff.listens.size == 1 ? EMPTY_STREAM : Answer.new(405) }
      handoff.mcp.spec_listener.spec_pause = ->(_error : Exception?) { handoff.change_sign_in }

      handoff.mcp.listen(resources: ["file:///private"], concurrency: false)

      sent.map(&.first).should eq(%w[resources/subscribe ping initialize notifications/initialized DELETE ping])
      handoff.client.spec_listens.should eq(1)
      handoff.listens.size.should eq(1)
    end

    it "reopens the same subscription with a refreshed token for its original grant" do
      handoff = Handoff.new(refresh_token: "refresh-1")
      sent = handoff.record
      handoff.streams { |_hit| handoff.listens.size == 1 ? EMPTY_STREAM : Answer.new(405) }
      OAuthSpec.issues("renewed")
      handoff.mcp.spec_listener.spec_pause = ->(error : Exception?) do
        raise error if error

        OAuthSpec.advance(121)
      end

      handoff.mcp.listen(resources: ["file:///private"], concurrency: false)

      sent.select { |request| request[0] == "resources/subscribe" }
        .should eq([{"resources/subscribe", "session", "Bearer access-1"},
                    {"resources/subscribe", "session", "Bearer renewed"}])
      handoff.listens.size.should eq(2)
    end

    it "replaces a running listener when a new sign-in explicitly requests the same filter" do
      handoff = Handoff.new
      handoff.record
      listens = [] of String?
      handoff.client.spec_listen = OAuthSpec.acknowledging { listens << handoff.client.version }

      begin
        2.times { handoff.mcp.listen(resources: ["file:///status"]) }
        handoff.change_sign_in
        handoff.mcp.listen(resources: ["file:///status"])

        listens.should eq(%w[2025-06-18 2025-11-25])
      ensure
        handoff.mcp.close
      end
    end

    it "uses the allocated session when the server sends a complete initialize result with an HTTP error" do
      handoff = Handoff.new
      sent = handoff.record
      handoff.initializes("replacement", {protocolVersion: "2025-11-25"}, status: 400)

      handoff.change_sign_in

      sent.should eq([{"notifications/initialized", "replacement", "Bearer access-2"},
                      {"DELETE", "session", "Bearer access-1"},
                      {"ping", "replacement", "Bearer access-2"}])
    end

    it "keeps a delayed recovery from replacing a newer handshake without a wire session ID" do
      handoff = Handoff.new
      client = handoff.client
      sent = handoff.record
      handoff.initializes(nil, {protocolVersion: "2025-11-25"}, note: true)
      handoff.change_sign_in
      http = client.spec_http
      handoff.switch_account("access-3")
      waiting = http.request_options
      expired = expect_raises(CrystalLLM::MCP::SessionExpired) do
        http.with_session(waiting) { raise "wrong account" }
      end
      handoff.switch_account("access-4")
      client.request("ping")

      client.spec_reconnect(expired.session, waiting)

      sent.select { |line| line[0] == "open" }
        .should eq([{"open", nil, "Bearer access-2"}, {"open", nil, "Bearer access-4"}])
      sent.last.should eq({"ping", nil, "Bearer access-4"})
    end

    it "negotiates again when a new account fails to initialize" do
      handoff = Handoff.new
      handoff.record
      handoff.initializes("invalid", error: {code: -32_603, message: "not ready"})

      expect_raises(CrystalLLM::MCP::Error, "not ready") { handoff.change_sign_in }
      handoff.overrides.delete("initialize")
      handoff.client.server["protocolVersion"].should eq("2025-11-25")
      handoff.client.request("ping").should be_empty

      posts("ping").map { |hit| {hit.header("Mcp-Session-Id"), hit.header("Mcp-Protocol-Version")} }
        .should eq([{"session-2", "2025-11-25"}])
      posts.count { |hit| hit.header("Mcp-Session-Id") == "invalid" }.should eq(0)
    end

    it "avoids opening a stream on a new sign-in after the subscription acknowledgment" do
      handoff = Handoff.new
      sent = handoff.record
      handoff.streams { |_hit| EMPTY_STREAM }

      expect_raises(CrystalLLM::MCP::SessionExpired) do
        handoff.client.listen(subscribing("file:///private")) { handoff.change_sign_in }
      end
      handoff.listens.should be_empty
      sent.last.should eq({"ping", "session-2", "Bearer access-2"})
    end

    it "ends a listening session on close and discards late events" do
      handoff = Handoff.new
      sent = handoff.record
      heard = [] of String
      last = nil
      handoff.streams do |_hit|
        handoff.client.close
        last = sent.last
        OAuthSpec.stream(updated)
      end

      handoff.client.listen(subscribing("file:///a")) { |event| heard << event["method"].as_s; nil }

      last.should eq({"DELETE", "session", "Bearer access-1"})
      heard.should eq([CrystalLLM::MCP::Client::ACKNOWLEDGED])
      handoff.deletions.size.should eq(1)
    end

    it "never lets an older page take over the session of a new sign-in" do
      handoff = Handoff.new
      sent = handoff.record

      expect_raises(CrystalLLM::UnauthorizedError) { handoff.client.list("tools/list", "tools") }
      handoff.client.request("ping")

      sent.select { |request| request[0] == "initialize" }.should eq([{"initialize", nil, "Bearer access-2"}])
      sent.last.should eq({"ping", "session-2", "Bearer access-2"})
    end

    it "does not delete a previous session with the next account" do
      handoff = Handoff.new
      sign_in("access-2")
      OAuthSpec.advance(121)
      handoff.mcp.spec_oauth.access_token.should eq("access-2")
      OAuthSpec.mcp.on("DELETE", "/mcp", Answer.new(200))

      handoff.mcp.close

      OAuthSpec.mcp.hits("DELETE", "/mcp").should be_empty
    end
  end

  it "does not replay a failed operation with another account after a session expires" do
    OAuthSpec.hold_clock
    sign_in("access-1", expires_in: 120)
    other = linear
    parameters = callback(other.authorization_url(redirect_uri: redirect_uri))
    OAuthSpec.issues("access-2")
    called = [] of String?
    OAuthSpec.mcp.on("POST", "/mcp") do |hit|
      case hit.json["method"]?
      when "initialize"                then result(hit, {protocolVersion: "2025-06-18"}, headers: {"Mcp-Session-Id" => "session"})
      when "notifications/initialized" then Answer.new(202)
      when "tools/call"
        called << hit.header("Authorization")
        next result(hit, {} of String => String) unless called.size == 1

        OAuthSpec.advance(121)
        other.authorize(parameters)
        Answer.new(404)
      else result(hit, {} of String => String)
      end
    end
    mcp = linear

    expect_raises(CrystalLLM::UnauthorizedError) { mcp.spec_client.request("tools/call", params({name: "add"})) }
    called.should eq(["Bearer access-1"])
    mcp.spec_oauth.access_token.should eq("access-2")
  end

  it "keeps one grant across pages of the same list" do
    sign_in("access-1")
    mcp = linear
    oauth = mcp.spec_oauth
    client = mcp.spec_client
    client.server
    parameters = callback(oauth.authorization_url(redirect_uri: redirect_uri))
    OAuthSpec.issues("access-2")
    sent = [] of String?
    OAuthSpec.mcp.on("POST", "/mcp") do |hit|
      sent << hit.header("Authorization")
      next result(hit, {tools: [] of String}) unless sent.size == 1

      oauth.authorize(parameters)
      result(hit, {tools: [] of String, nextCursor: "next"})
    end

    client.list("tools/list", "tools")
    client.list("tools/list", "tools")
    sent.should eq(["Bearer access-1", "Bearer access-1", "Bearer access-2"])
  end

  it "keeps the original grant when the server asks discovery to repeat its protocol version" do
    sign_in("access-1")
    mcp = linear
    oauth = mcp.spec_oauth
    parameters = callback(oauth.authorization_url(redirect_uri: redirect_uri))
    OAuthSpec.issues("access-2")
    sent = [] of String?
    OAuthSpec.mcp.on("POST", "/mcp") do |hit|
      sent << hit.header("Authorization")
      next result(hit, {supportedVersions: ["2026-07-28"]}) unless sent.size == 1

      oauth.authorize(parameters)
      Answer.json({jsonrpc: "2.0", id: hit.json["id"],
                   error: {code: -32_022, message: "Try again", data: {supported: ["2026-07-28"]}}})
    end

    mcp.spec_client.server
    sent.should eq(["Bearer access-1", "Bearer access-1"])
    oauth.access_token.should eq("access-2")
  end

  it "picks up a later sign-in once its own token expires" do
    OAuthSpec.hold_clock
    sign_in("access-1", expires_in: 3600)
    oauth = linear.spec_oauth
    oauth.access_token.should eq("access-1")
    sign_in("access-2")

    OAuthSpec.advance(3601)
    oauth.access_token.should eq("access-2")
    OAuthSpec.token_hits.size.should eq(2)
  end

  it "does not replay a rejected request under a later sign-in to a possibly different account" do
    sign_in("stale")
    mcp = linear
    mcp.authorized?.should be_true
    sign_in("access-2")

    expect_raises(CrystalLLM::UnauthorizedError) { mcp.tools }
    posts.count { |hit| hit.header("Authorization") == "Bearer access-2" }.should eq(0)
    mcp.spec_oauth.access_token.should eq("access-2")
    OAuthSpec.token_hits.size.should eq(2)
  end

  it "does not recover a rejected token from a pending sign-in alone" do
    sign_in("stale")
    mcp = linear
    mcp.authorized?.should be_true
    linear.deauthorize
    linear.authorization_url(redirect_uri: redirect_uri)

    mcp.spec_oauth.recover(challenge).should be_nil
    mcp.authorized?.should be_false
    store.read(key).not_nil!.has_key?("pending").should be_true
  end

  it "never retries a request sent before the first sign-in began under that new account" do
    OAuthSpec.issues("access-1")
    OAuthSpec.mcp.on("POST", "/mcp") do |hit|
      next OAuthSpec.mcp_answer(hit) if hit.header("Authorization")

      signer = linear.spec_oauth
      signer.authorize(callback(signer.authorization_url(redirect_uri: redirect_uri)))
      Answer.new(401, {"WWW-Authenticate" => OAuthSpec.challenge})
    end
    mcp = linear

    expect_raises(CrystalLLM::UnauthorizedError) { mcp.tools }
    posts.size.should eq(1)
    OAuthSpec.token_hits.size.should eq(1)
    mcp.spec_oauth.access_token.should eq("access-1")
  end

  it "leaves a sign-in completed during an anonymous request for the next request" do
    mcp = linear
    parameters = callback(mcp.authorization_url(redirect_uri: redirect_uri))
    oauth = mcp.spec_oauth
    oauth.authorization_headers.should be_empty
    linear.authorize(parameters)

    oauth.recover(challenge).should be_nil
    oauth.access_token.should eq("access-1")
    OAuthSpec.token_hits.size.should eq(1)
  end

  it "stops after the rejection when there is no replacement" do
    sign_in("stale")
    linear.spec_oauth.recover(challenge).should be_nil
    OAuthSpec.token_hits.size.should eq(1)
  end
end
