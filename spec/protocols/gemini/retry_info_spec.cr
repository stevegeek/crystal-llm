# ported from spec/ruby_llm/protocols/gemini/retry_info_spec.rb @ ruby_llm 2.2.3.

require "../../spec_helper"
require "../../support/gemini_provider"
require "../../../src/crystal_llm/providers/vertexai"

private def response_with(body) : CrystalLLM::Transport::Response
  CrystalLLM::Transport::Response.new(status: 429,
    body: body.is_a?(String) || body.nil? ? body : CrystalLLM::Support::JSONValue.any(body),
    headers: HTTP::Headers.new)
end

private def json(text : String) : JSON::Any
  JSON.parse(text)
end

private def rate_limited(*details : String) : JSON::Any
  json(%({"error": {"code": 429, "status": "RESOURCE_EXHAUSTED", "details": [#{details.join(", ")}]}}))
end

# *delay* is the JSON of the value.
private def retry_info(delay : String) : String
  %({"@type": "type.googleapis.com/google.rpc.RetryInfo", "retryDelay": #{delay}})
end

private def vertexai : CrystalLLM::Providers::VertexAI
  config = CrystalLLM::Configuration.new
  config.vertexai_project_id = "test-project"
  config.vertexai_location = "global"
  CrystalLLM::Providers::VertexAI.new(config)
end

describe CrystalLLM::Protocols::Gemini::RetryInfo do
  {% for pair in [{"CrystalLLM::Providers::Gemini", "GeminiSpec.provider"}, {"CrystalLLM::Providers::VertexAI", "vertexai"}] %}
  describe "{{ pair[0].id }}#retry_delay" do
    provider = ->{ {{ pair[1].id }} }

    it "reads whole seconds" do
      provider.call.retry_delay(response_with(rate_limited(retry_info(%("30s"))))).should eq(30.0)
    end

    it "reads fractional seconds" do
      provider.call.retry_delay(response_with(rate_limited(retry_info(%("1.5s"))))).should eq(1.5)
    end

    it "reads a body that has not been parsed" do
      provider.call.retry_delay(response_with(rate_limited(retry_info(%("12s"))).to_json)).should eq(12.0)
    end

    it "reads the array a streaming error can arrive in" do
      provider.call.retry_delay(response_with([rate_limited(retry_info(%("12s")))])).should eq(12.0)
    end

    it "finds RetryInfo among other details" do
      quota_failure = %({"@type": "type.googleapis.com/google.rpc.QuotaFailure", "violations": []})

      provider.call.retry_delay(response_with(rate_limited(quota_failure, retry_info(%("7s"))))).should eq(7.0)
    end

    [%("30"), %("s"), %("-5s"), %("1.s"), %(".5s"), %("1e3s"), %("30s\\n"), %("1m"), "30", "null",
     %({"seconds": 30})].each do |value|
      it "ignores a retryDelay of #{value}" do
        provider.call.retry_delay(response_with(rate_limited(retry_info(value)))).should be_nil
      end
    end

    [
      nil,
      "",
      "Too many requests",
      json(%({"error": "quota"})),
      json(%({"error": {"details": "quota"}})),
      json(%({"error": {"details": ["quota"]}})),
      json(%({"error": {"code": 429}})),
    ].each do |body|
      it "finds nothing in #{body.inspect}" do
        provider.call.retry_delay(response_with(body)).should be_nil
      end
    end

    # Additions: the shapes ruby_llm's `flatten` and `flat_map` let through.
    it "takes the longest of several delays" do
      body = rate_limited(retry_info(%("3s")), retry_info(%("9.25s")), retry_info(%("4s")))

      provider.call.retry_delay(response_with(body)).should eq(9.25)
    end

    it "reads arrays nested in arrays, and details given as one object" do
      nested = json(%([[#{rate_limited(retry_info(%("5s"))).to_json}], "text", 3]))
      single = json(%({"error": {"details": #{retry_info(%("6s"))}}}))

      provider.call.retry_delay(response_with(nested)).should eq(5.0)
      provider.call.retry_delay(response_with(single)).should eq(6.0)
    end

    it "reads the longest duration the pattern allows" do
      provider.call.retry_delay(response_with(rate_limited(retry_info(%("999999999999.123456789s")))))
        .should eq(999999999999.123456789)
      provider.call.retry_delay(response_with(rate_limited(retry_info(%("1.1234567891s"))))).should be_nil
    end
  end
  {% end %}

  # Addition: the delay reaches the retry of a real request.
  it "waits the delay Google asked for before the request is retried" do
    limited = FakeLLM.json(rate_limited(retry_info(%("1.5s"))).to_json, status: 429)
    answer = FakeLLM.json(%({"embeddings": [{"values": [0.1, 0.2]}]}))

    GeminiSpec.with_server(limited, answer) do |provider, requests|
      embedding = provider.embed("Ruby", model: GeminiSpec.model("gemini-embedding-001"), dimensions: nil)

      embedding.vectors.should eq([0.1, 0.2])
      requests.size.should eq(2)
      TransportSpec.delays.should eq([1.5])
    end
  end
end
