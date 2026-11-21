# ported from spec/ruby_llm/providers/openrouter/parse_error_spec.rb @ ruby_llm 2.2.3.

require "../../spec_helper"
require "../../support/openrouter_provider"

# An error body as it arrives: the raw text of a failed HTTP response, or the
# parsed JSON a stream reports.
private def parse_error(body : String, *, raw : Bool = true) : String | JSON::Any | Nil
  response = CrystalLLM::Transport::Response.new(status: 400, body: raw ? JSON::Any.new(body) : JSON.parse(body))
  OpenRouterSpec.provider.parse_error(response)
end

describe CrystalLLM::Providers::OpenRouter do
  describe "#parse_error" do
    it "appends nested provider message from metadata.raw when present" do
      raw = %({"error": {"code": "unsupported_country_region_territory",
        "message": "Country, region, or territory not supported", "type": "request_forbidden"}})
      body = %({"error": {"message": "Provider returned error", "code": 403,
        "metadata": {"raw": #{raw.to_json}, "provider_name": "OpenAI"}}, "user_id": "user_2"})

      parse_error(body).should eq("Provider returned error - Country, region, or territory not supported")
      parse_error(body, raw: false).should eq(
        "Provider returned error - Country, region, or territory not supported")
    end

    it "returns the top-level message when metadata.raw is missing" do
      parse_error(%({"error": {"message": "Provider returned error", "code": 403}})).should eq(
        "Provider returned error")
    end

    it "joins a list of errors" do
      parse_error(%([{"error": {"message": "first"}}, {"error": {"message": "second"}}]), raw: false).should eq(
        "first. second")
    end

    it "skips empty list entries" do
      parse_error(%([null, "", {"error": []}, {"error": {"message": "second"}}]), raw: false).should eq("second")
    end

    it "passes a body it cannot interpret through" do
      parse_error("42", raw: false).should eq(JSON::Any.new(42_i64))
      parse_error("upstream is down").should eq("upstream is down")
    end

    it "is nil for an empty body" do
      parse_error("null", raw: false).should be_nil
      parse_error("").should be_nil
    end

    it "ignores a raw payload that is not a JSON object" do
      parse_error(%({"error": {"message": "Provider returned error", "metadata": {"raw": "not json"}}}),
        raw: false).should eq("Provider returned error")
    end

    it "handles a string error value" do
      parse_error(%({"error": "upstream 502"})).should eq("upstream 502")
    end

    it "joins messages from an array error value" do
      parse_error(%({"error": [{"message": "first failure"}, "second failure"]})).should eq(
        "first failure. second failure")
    end

    it "ignores non-object metadata" do
      parse_error(%({"error": {"message": "Provider returned error", "metadata": "raw text"}})).should eq(
        "Provider returned error")
    end

    it "handles a string error nested in metadata.raw" do
      raw = %({"error": "upstream detail"})

      parse_error(%({"error": {"message": "Provider returned error", "metadata": {"raw": #{raw.to_json}}}}))
        .should eq("Provider returned error - upstream detail")
    end
  end
end
