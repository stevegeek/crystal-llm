# ported from spec/ruby_llm/protocols/anthropic/models_spec.rb @ ruby_llm 2.3.0
#
# Where ruby_llm stubs the connection, the pages here come from a server on
# 127.0.0.1.
require "../anthropic_helper"

private def parse_models(body : String) : Array(CrystalLLM::Model)
  response = CrystalLLM::Transport::Response.new(status: 200, body: AnthropicSpec.j(body))
  AnthropicSpec.protocol.parse_list_models_response(response, "anthropic")
end

describe CrystalLLM::Protocols::Anthropic::Models do
  describe "#parse_list_models_response" do
    it "returns minimal provider metadata for models covered by models.dev" do
      model = parse_models(%({"data": [{"id": "claude-sonnet-4-5", "display_name": "Claude Sonnet 4.5",
                                        "created_at": "2026-01-02T03:04:05Z"}]})).first

      model.id.should eq("claude-sonnet-4-5")
      model.name.should eq("Claude Sonnet 4.5")
      model.provider.should eq("anthropic")
      model.created_at.should eq(Time.utc(2026, 1, 2, 3, 4, 5))
      model.family.should be_nil
      model.context_window.should be_nil
      model.max_output_tokens.should be_nil
      model.capabilities.should be_empty
      model.pricing.to_h.should be_empty
    end

    it "reads limits and capabilities the API reports" do
      model = parse_models(%({"data": [{"id": "claude-opus-5", "display_name": "Claude Opus 5",
        "created_at": "2026-07-24T00:00:00Z", "max_input_tokens": 1000000, "max_tokens": 128000,
        "capabilities": {
          "batch": {"supported": true}, "citations": {"supported": true}, "code_execution": {"supported": true},
          "image_input": {"supported": true}, "pdf_input": {"supported": true},
          "structured_outputs": {"supported": true}, "thinking": {"supported": true},
          "effort": {"supported": false}}}]})).first

      model.context_window.should eq(1_000_000)
      model.max_output_tokens.should eq(128_000)
      model.capabilities.sort.should eq(%w[batch citations reasoning structured_output vision])
      (model.capabilities - CrystalLLM::Models::Schema::CAPABILITIES).should be_empty
    end

    it "leaves out capabilities the API reports as unsupported" do
      models = parse_models(%({"data": [{"id": "claude-haiku-4-5", "created_at": "2026-01-02T03:04:05Z",
        "capabilities": {"citations": {"supported": false}, "batch": true, "thinking": {"supported": true}}}]}))

      models.first.capabilities.should eq(%w[reasoning])
      models.first.name.should eq("claude-haiku-4-5")
    end

    it "reads no models from a body without a list" do
      parse_models("{}").should be_empty
    end
  end

  describe "#list_models" do
    it "follows the pages the API reports" do
      pages = [
        FakeLLM.json(%({"data": [{"id": "claude-opus-5", "created_at": "2026-07-24T00:00:00Z"}], "has_more": true,
                        "last_id": "claude-opus-5"})),
        FakeLLM.json(%({"data": [{"id": "claude-haiku-4-5", "created_at": "2026-01-02T03:04:05Z"}],
                        "has_more": false})),
      ]

      AnthropicSpec.with_server(pages) do |provider, requests|
        provider.list_models.map(&.id).should eq(%w[claude-opus-5 claude-haiku-4-5])

        requests.map(&.resource).should eq(["/v1/models?limit=1000", "/v1/models?limit=1000&after_id=claude-opus-5"])
        requests.first.headers["x-api-key"].should eq("test-key")
        requests.first.headers["anthropic-version"].should eq("2023-06-01")
      end
    end
  end

  describe "#parse_cache_write_tokens" do
    it "sums the lifetimes of a message_delta that reports only a breakdown" do
      data = AnthropicSpec.j(%({"type": "message_delta", "usage": {"cache_creation":
        {"ephemeral_5m_input_tokens": 3, "ephemeral_1h_input_tokens": 4}}})).as_h

      AnthropicSpec.protocol.cache_write_tokens(data).should eq(7)
    end
  end
end
