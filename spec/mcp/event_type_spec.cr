# ported from spec/ruby_llm/mcp/event_type_spec.rb @ ruby_llm 2.3.0
require "../spec_helper"
require "../support/mcp_helpers"

module EventTypeSpec
  SECRET = "whsec_#{Base64.strict_encode("a signing key of thirty-two bytes")}"
  URL    = "https://app.example.com/mcp_events"
  OFFERS = %({"extensions": {"io.modelcontextprotocol/events": {}}})
  LISTED = [
    {name: "incident.created", description: "Fires when an incident is created", delivery: %w[webhook push poll],
     inputSchema: {type: "object", properties: {severity: {type: "string"},
                                                region: {"type": "string", "x-mcp-header": "Region"}}},
     payloadSchema: {type: "object", properties: {incidentId: {type: "string"}}}}.to_json,
    {name: "email.received", delivery: ["poll"]}.to_json,
    {name: "broken", delivery: ["poll"],
     inputSchema: {type: "object", properties: {region: {"type": "object", "x-mcp-header": "Region"}}}}.to_json,
  ]

  SUBSCRIBED = %({"result": {"id": "sub_a3f1", "refreshBefore": "2026-02-19T16:30:00Z", "cursor": "cursor_1", "truncated": false}})
  POLLED     = %({"result": {"events": [{"eventId": "evt_001", "name": "incident.created",
    "timestamp": "2026-02-19T15:30:00Z", "data": {"incidentId": "INC-1"}}],
    "cursor": "history_99842", "truncated": true, "hasMore": true, "nextPollMs": 30000}})

  class Declared < CrystalLLM::MCP
    extension :events
  end

  # Yields an MCP named pager and its server, which gives *answer* to every
  # request but the ones that list its events.
  def self.pager(answer : String = "{}", *, capabilities : String = OFFERS, log_bodies : Bool? = nil,
                 & : CrystalLLM::MCP, MCPStreams::Server ->) : Nil
    server = MCPStreams::Server.new do |request, reply|
      case request.rpc_method
      when "server/discover"
        reply.json({result: {supportedVersions: ["2026-07-28"], capabilities: JSON.parse(capabilities)}})
      when "events/list"
        page = request.body.not_nil!.dig?("params", "cursor").try(&.as_s.to_i) || 0
        result = {"events" => JSON::Any.new([JSON.parse(LISTED[page])])}
        result["nextCursor"] = JSON::Any.new((page + 1).to_s) if page < 2
        reply.json({"result" => result})
      else
        reply.json(JSON.parse(answer).as_h)
      end
    end
    mcp = CrystalLLM.context { |config| config.log_bodies = log_bodies }.mcp(url: server.url, name: "pager")
    yield mcp, server
  ensure
    mcp.try(&.close)
    server.try(&.close)
  end

  def self.sent(server : MCPStreams::Server, method : String) : MCPStreams::Request
    server.requests_for(method).last
  end

  def self.params(server : MCPStreams::Server, method : String) : Hash(String, JSON::Any)
    sent(server, method).body.not_nil!["params"].as_h
  end

  def self.json(text : String) : JSON::Any
    JSON.parse(text)
  end
end

describe CrystalLLM::MCP::EventType do
  describe "listing" do
    it "lists every page of the event types a server announces" do
      EventTypeSpec.pager do |mcp|
        mcp.event_types.map(&.name).should eq(%w[incident.created email.received])
        type = mcp.event_types.first
        type.description.should eq("Fires when an incident is created")
        type.delivery.should eq(%w[webhook push poll])
        type.parameters_schema.not_nil!["type"].should eq("object")
        type.payload_schema.not_nil!["properties"].should eq(EventTypeSpec.json(%({"incidentId": {"type": "string"}})))
        type.arguments.should be_empty
      end
    end

    it "asks the server once" do
      EventTypeSpec.pager do |mcp, server|
        2.times { mcp.event_types }

        server.requests_for("events/list").size.should eq(3)
      end
    end

    it "leaves out an event type whose headers are invalid, with a warning" do
      EventTypeSpec.pager do |mcp|
        log = capture_log { mcp.event_types }

        log.should contain("Ignoring MCP event broken: it declares invalid x-mcp-header values")
      end
    end

    it "inspects as one short line" do
      EventTypeSpec.pager do |mcp|
        mcp.event_type("email.received", from: "*@example.com").inspect
          .should eq(%(#<CrystalLLM::MCP::EventType name: "email.received", delivery: ["poll"], ) +
                     %(arguments: {"from":"*@example.com"}>))
      end
    end

    it "lists the event types of a server that declares events as a capability of their own" do
      EventTypeSpec.pager(capabilities: %({"tools": {}, "events": {}})) do |mcp|
        mcp.event_types.size.should eq(2)
      end
    end

    context "with a server without events" do
      it "lists none, without asking" do
        EventTypeSpec.pager(capabilities: %({"tools": {}})) do |mcp, server|
          mcp.event_types.should be_empty
          server.requests_for("events/list").should be_empty
        end
      end

      it "raises for an event type" do
        EventTypeSpec.pager(capabilities: %({"tools": {}})) do |mcp|
          expect_raises(CrystalLLM::MCP::Error, "pager does not announce incident.created events") do
            mcp.event_type("incident.created")
          end
        end
      end
    end
  end

  describe "#poll" do
    it "starts from now without a cursor, with the headers the server routes on" do
      EventTypeSpec.pager(EventTypeSpec::POLLED) do |mcp, server|
        mcp.event_type("incident.created", severity: "P1", region: "us-west1").poll

        params = EventTypeSpec.params(server, "events/poll")
        params["name"].should eq("incident.created")
        params["arguments"].should eq(EventTypeSpec.json(%({"severity": "P1", "region": "us-west1"})))
        params["cursor"].raw.should be_nil
        params.has_key?("maxAgeMs").should be_false
        params.has_key?("maxEvents").should be_false
        headers = EventTypeSpec.sent(server, "events/poll").headers
        headers["mcp-method"].should eq("events/poll")
        headers["mcp-name"].should eq("incident.created")
        headers["mcp-param-region"].should eq("us-west1")
      end
    end

    it "polls from a cursor, within an age and a limit" do
      EventTypeSpec.pager(EventTypeSpec::POLLED) do |mcp, server|
        mcp.event_type("incident.created").poll(cursor: "history_1", max_age: 300, limit: 50)

        params = EventTypeSpec.params(server, "events/poll")
        params["cursor"].should eq("history_1")
        params["maxAgeMs"].should eq(300_000)
        params["maxEvents"].should eq(50)
        params["arguments"].as_h.should be_empty
      end
    end

    it "returns the events and where to poll from next" do
      EventTypeSpec.pager(EventTypeSpec::POLLED) do |mcp|
        page = mcp.event_type("incident.created").poll

        page.cursor.should eq("history_99842")
        page.more?.should be_true
        page.truncated?.should be_true
        page.poll_interval.should eq(30.0)
        page.empty?.should be_false
        page.map(&.id).should eq(["evt_001"])
        event = page.first
        event.name.should eq("incident.created")
        event.timestamp.should eq(Time.utc(2026, 2, 19, 15, 30))
        event.data.should eq({"incidentId" => JSON::Any.new("INC-1")})
        event.cursor.should be_nil
        page.inspect.should eq(
          %(#<CrystalLLM::MCP::EventPage events: 1, cursor: "history_99842", more: true, truncated: true>))
        event.inspect.should eq(
          %(#<CrystalLLM::MCP::Event id: "evt_001", name: "incident.created", timestamp: "2026-02-19T15:30:00Z">))
      end
    end

    it "returns an empty page when nothing happened" do
      EventTypeSpec.pager(%({"result": {"events": [], "cursor": null}})) do |mcp|
        page = mcp.event_type("incident.created").poll

        page.empty?.should be_true
        page.cursor.should be_nil
        page.more?.should be_false
        page.truncated?.should be_false
        page.poll_interval.should be_nil
      end
    end

    it "raises with the code of the server when the server refuses" do
      EventTypeSpec.pager(%({"error": {"code": -32024, "message": "Forbidden"}})) do |mcp|
        error = expect_raises(CrystalLLM::MCP::Error) { mcp.event_type("incident.created").poll }
        error.code.should eq(-32_024)
      end
    end
  end

  describe "#subscribe" do
    it "asks the server to post the events to the address" do
      EventTypeSpec.pager(EventTypeSpec::SUBSCRIBED) do |mcp, server|
        mcp.event_type("incident.created", severity: "P1").subscribe(url: EventTypeSpec::URL, secret: EventTypeSpec::SECRET)

        EventTypeSpec.params(server, "events/subscribe").reject("_meta").to_json.should eq(
          {name: "incident.created", arguments: {severity: "P1"},
           delivery: {mode: "webhook", url: EventTypeSpec::URL, secret: EventTypeSpec::SECRET}, cursor: nil}.to_json)
        EventTypeSpec.sent(server, "events/subscribe").headers["mcp-name"].should eq("incident.created")
      end
    end

    it "keeps the secret out of a debug log that logs bodies" do
      log = capture_log do
        EventTypeSpec.pager(EventTypeSpec::SUBSCRIBED, log_bodies: true) do |mcp|
          mcp.event_type("incident.created").subscribe(url: EventTypeSpec::URL, secret: EventTypeSpec::SECRET)
        end
      end

      log.should contain("POST")
      log.should_not contain(EventTypeSpec::SECRET)
    end

    it "subscribes from a cursor, within an age, for a while" do
      EventTypeSpec.pager(EventTypeSpec::SUBSCRIBED) do |mcp, server|
        mcp.event_type("incident.created")
          .subscribe(url: EventTypeSpec::URL, secret: EventTypeSpec::SECRET, cursor: "cursor_0", max_age: 300, ttl: 3600)

        params = EventTypeSpec.params(server, "events/subscribe")
        params["cursor"].should eq("cursor_0")
        params["maxAgeMs"].should eq(300_000)
        params["ttlMs"].should eq(3_600_000)
      end
    end

    it "returns the subscription" do
      EventTypeSpec.pager(EventTypeSpec::SUBSCRIBED) do |mcp|
        subscription = mcp.event_type("incident.created").subscribe(url: EventTypeSpec::URL, secret: EventTypeSpec::SECRET)

        subscription.id.should eq("sub_a3f1")
        subscription.refresh_before.should eq(Time.utc(2026, 2, 19, 16, 30))
        subscription.cursor.should eq("cursor_1")
        subscription.truncated?.should be_false
        subscription.last_error.should be_nil
        subscription.inspect.should eq(
          %(#<CrystalLLM::MCP::EventSubscription id: "sub_a3f1", refresh_before: "2026-02-19T16:30:00Z">))
      end
    end

    it "asks for no expiry and reads what the server says about its deliveries" do
      answer = %({"result": {"id": "sub_a3f1", "refreshBefore": null, "cursor": null, "truncated": true,
        "deliveryStatus": {"active": false, "lastError": "http_4xx"}}})
      EventTypeSpec.pager(answer) do |mcp, server|
        subscription = mcp.event_type("incident.created")
          .subscribe(url: EventTypeSpec::URL, secret: EventTypeSpec::SECRET, ttl: Float64::INFINITY)

        params = EventTypeSpec.params(server, "events/subscribe")
        params.has_key?("ttlMs").should be_true
        params["ttlMs"].raw.should be_nil
        subscription.refresh_before.should be_nil
        subscription.truncated?.should be_true
        subscription.last_error.should eq("http_4xx")
      end
    end
  end

  describe "#unsubscribe" do
    it "ends the subscription that posts to the address" do
      EventTypeSpec.pager(%({"result": {}})) do |mcp, server|
        incidents = mcp.event_type("incident.created", severity: "P1")

        incidents.unsubscribe(url: EventTypeSpec::URL).should be(incidents)

        EventTypeSpec.params(server, "events/unsubscribe").reject("_meta").to_json.should eq(
          {name: "incident.created", arguments: {severity: "P1"},
           delivery: {mode: "webhook", url: EventTypeSpec::URL}}.to_json)
      end
    end
  end

  it "declares the extension by name" do
    EventTypeSpec::Declared.extensions.should eq(
      {"io.modelcontextprotocol/events" => {} of String => JSON::Any})
  end
end
