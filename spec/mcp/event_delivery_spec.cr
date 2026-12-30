# ported from spec/ruby_llm/mcp/event_delivery_spec.rb @ ruby_llm 2.3.0
#
# Upstream stubs the clock for the Standard Webhooks reference signature.
# Here the delivery's signature check is reopened to hold its clock.
require "../spec_helper"

class CrystalLLM::MCP::EventDelivery
  class_property spec_now : Time? = nil

  private def now : Time
    EventDelivery.spec_now || previous_def
  end
end

module EventDeliverySpec
  SECRET       = "whsec_#{Base64.strict_encode("a signing key of thirty-two bytes")}"
  OTHER_SECRET = "whsec_#{Base64.strict_encode("another key that is long enough")}"
  BODY         = {eventId: "evt_789", name: "incident.created", timestamp: "2026-02-19T16:00:00Z",
                  data: {incidentId: "INC-1234"}, cursor: "cursor_xyz"}.to_json

  # An object that looks its headers up itself.
  record RequestHeaders, env : Hash(String, String) do
    def []?(name : String) : String?
      env[name]?
    end
  end

  def self.signature(secret : String, id : String, timestamp : Int64, body : String) : String
    key = Base64.decode(secret.lchop("whsec_"))
    "v1,#{Base64.strict_encode(OpenSSL::HMAC.digest(:sha256, key, "#{id}.#{timestamp}.#{body}"))}"
  end

  def self.headers(body : String = BODY, *, signed_with : Array(String) = [SECRET],
                   timestamp : Int64 = Time.utc.to_unix) : Hash(String, String)
    id = "msg_2KWPBgLlAfxdpx2AI54pPJ85f4W"
    {"webhook-id" => id, "webhook-timestamp" => timestamp.to_s,
     "webhook-signature" => signed_with.join(" ") { |key| signature(key, id, timestamp, body) },
     "X-MCP-Subscription-Id" => "sub_a3f1c8e2b0d49f7e"}
  end

  def self.delivery(headers = headers(), body : String | Bytes = BODY, secret = SECRET) : CrystalLLM::MCP::EventDelivery
    CrystalLLM::MCP::EventDelivery.new(headers, body, secret: secret)
  end

  # The delivery of *body*, signed.
  def self.signed(body) : CrystalLLM::MCP::EventDelivery
    delivery(headers(body.to_json), body.to_json)
  end
end

describe CrystalLLM::MCP::EventDelivery do
  it "reads an event the server signed" do
    delivery = EventDeliverySpec.delivery

    delivery.kind.should eq("event")
    delivery.id.should eq("msg_2KWPBgLlAfxdpx2AI54pPJ85f4W")
    delivery.cursor.should eq("cursor_xyz")
    delivery.subscription_id.should eq("sub_a3f1c8e2b0d49f7e")
    delivery.secret.should eq(EventDeliverySpec::SECRET)
    delivery.challenge.should be_nil
    delivery.error.should be_nil
    event = delivery.event.not_nil!
    event.id.should eq("evt_789")
    event.name.should eq("incident.created")
    event.cursor.should eq("cursor_xyz")
    event.timestamp.should eq(Time.utc(2026, 2, 19, 16))
    event.data.should eq({"incidentId" => JSON::Any.new("INC-1234")})
  end

  it "matches the standard webhooks reference signature" do
    reference = "whsec_#{%w[MfKQ9r8GKYqrTwjU PD8ILPZIo2LaLaSw].join}"
    signed = {"webhook-id" => "msg_p5jXN8AQM9LWM0D4loKWxJek", "webhook-timestamp" => "1614265330",
              "webhook-signature" => "v1,g0hM9SsE+OTPJTGt/tmIKtSyZlE3uFJELVlNIOLJ1OE="}
    CrystalLLM::MCP::EventDelivery.spec_now = Time.unix(1_614_265_330)

    EventDeliverySpec.delivery(signed, %({"test": 2432232314}), reference).kind.should eq("event")
  ensure
    CrystalLLM::MCP::EventDelivery.spec_now = nil
  end

  it "reads the headers of a request, whatever their case" do
    upcased = EventDeliverySpec.headers.transform_keys(&.upcase)
    http = HTTP::Headers.new
    upcased.each { |name, value| http[name] = value }

    EventDeliverySpec.delivery(upcased).subscription_id.should eq("sub_a3f1c8e2b0d49f7e")
    EventDeliverySpec.delivery(http, EventDeliverySpec::BODY.to_slice).subscription_id.should eq("sub_a3f1c8e2b0d49f7e")
  end

  it "reads the headers of a request object that looks them up itself" do
    request_headers = EventDeliverySpec::RequestHeaders.new(EventDeliverySpec.headers)

    EventDeliverySpec.delivery(request_headers).kind.should eq("event")
  end

  it "accepts a delivery signed with either secret while the server rotates them" do
    signed = EventDeliverySpec.headers(signed_with: [EventDeliverySpec::OTHER_SECRET, EventDeliverySpec::SECRET])

    EventDeliverySpec.delivery(signed).secret.should eq(EventDeliverySpec::SECRET)
  end

  it "returns which of several secrets signed the delivery" do
    signed = EventDeliverySpec.headers(signed_with: [EventDeliverySpec::OTHER_SECRET])
    secrets = [EventDeliverySpec::SECRET, EventDeliverySpec::OTHER_SECRET]

    EventDeliverySpec.delivery(signed, secret: secrets).secret.should eq(EventDeliverySpec::OTHER_SECRET)
  end

  it "skips signatures of versions it does not check" do
    signed = EventDeliverySpec.headers
    signed["webhook-signature"] = "v1a,bm90IGEgc2lnbmF0dXJl #{signed["webhook-signature"]}"

    EventDeliverySpec.delivery(signed).kind.should eq("event")
  end

  it "raises when the body changed after it was signed" do
    expect_raises(CrystalLLM::MCP::Error, "The signature of the MCP event delivery does not match") do
      EventDeliverySpec.delivery(body: EventDeliverySpec::BODY.sub("INC-1234", "INC-9999"))
    end
  end

  it "raises when another secret signed the delivery" do
    signed = EventDeliverySpec.headers(signed_with: [EventDeliverySpec::OTHER_SECRET])

    expect_raises(CrystalLLM::MCP::Error, /does not match/) { EventDeliverySpec.delivery(signed) }
  end

  it "rejects empty or invalid secrets even when signed with an empty key" do
    forged = EventDeliverySpec.headers(signed_with: [""])

    ["", "whsec_", nil, "whsec_!!!", [EventDeliverySpec::SECRET, ""], [EventDeliverySpec::SECRET, nil]].each do |bad|
      expect_raises(CrystalLLM::MCP::Error, /does not match/) { EventDeliverySpec.delivery(forged, secret: bad) }
    end
  end

  it "skips empty or invalid secrets when a later secret matches" do
    secrets = ["", nil, "whsec_!!!", EventDeliverySpec::SECRET]

    EventDeliverySpec.delivery(secret: secrets).secret.should eq(EventDeliverySpec::SECRET)
  end

  it "raises when the delivery has no signature" do
    expect_raises(CrystalLLM::MCP::Error, /too old/) { EventDeliverySpec.delivery({} of String => String) }
    expect_raises(CrystalLLM::MCP::Error, /does not match/) do
      EventDeliverySpec.delivery(EventDeliverySpec.headers.reject("webhook-signature"))
    end
  end

  it "raises when the delivery is more than five minutes old" do
    old = EventDeliverySpec.headers(timestamp: Time.utc.to_unix - 301)

    expect_raises(CrystalLLM::MCP::Error, "The MCP event delivery is too old") { EventDeliverySpec.delivery(old) }
  end

  it "raises when a signed body is not JSON" do
    expect_raises(CrystalLLM::MCP::Error, "The MCP event delivery is not JSON") do
      EventDeliverySpec.delivery(EventDeliverySpec.headers("nope"), "nope")
    end
  end

  it "raises when a signed JSON body is not an object" do
    ["null", "[]", "123", %("text")].each do |payload|
      expect_raises(CrystalLLM::MCP::Error, "The MCP event delivery must be a JSON object") do
        EventDeliverySpec.delivery(EventDeliverySpec.headers(payload), payload)
      end
    end
  end

  it "reads the challenge of a verification" do
    delivery = EventDeliverySpec.signed({type: "verification", challenge: "a-single-use-random-value"})

    delivery.kind.should eq("verification")
    delivery.challenge.should eq("a-single-use-random-value")
    delivery.event.should be_nil
  end

  it "reads the cursor of a gap" do
    delivery = EventDeliverySpec.signed({type: "gap", cursor: "cursor_fresh"})

    delivery.kind.should eq("gap")
    delivery.cursor.should eq("cursor_fresh")
  end

  it "reads why a subscription ended" do
    delivery = EventDeliverySpec.signed(
      {type: "terminated", error: {code: -32_024, message: "Forbidden", data: {reason: "Access revoked"}}})

    delivery.kind.should eq("terminated")
    error = delivery.error.not_nil!
    error.code.should eq(-32_024)
    error.provider_message.should eq("Forbidden")
    error.data.should eq(JSON.parse(%({"reason": "Access revoked"})))
  end

  it "inspects as one short line" do
    EventDeliverySpec.delivery.inspect.should eq(
      %(#<CrystalLLM::MCP::EventDelivery kind: "event", id: "msg_2KWPBgLlAfxdpx2AI54pPJ85f4W", ) +
      %(subscription_id: "sub_a3f1c8e2b0d49f7e">))
  end
end
