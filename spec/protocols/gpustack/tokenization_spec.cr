# ported from spec/ruby_llm/protocols/gpustack/tokenization_spec.rb @ ruby_llm 2.2.3
#
# ruby_llm counts a conversation's tokens through `Chat#count_tokens`; here
# the provider's `count_tokens` takes the messages a chat would send.
require "../../spec_helper"
require "../../support/compatible_providers"
require "../../support/fake_operations"

private class Weather < CrystalLLM::Tool
  description "Reports the weather"
end

private def tokenize(text : String) : CrystalLLM::Tokenization
  CrystalLLM.tokenize(text, model: GPUStackSpec::MODEL, provider: :gpustack, assume_model_exists: true)
end

private def count_tokens(messages : Array(CrystalLLM::Message), **options) : Int64
  CrystalLLM::Providers::GPUStack.new(CrystalLLM.config).count_tokens(messages, **options, model: GPUStackSpec.model)
end

describe CrystalLLM::Protocols::GPUStack::Tokenization do
  it "uses the model proxy tokenizer and preserves IDs and raw backend metadata without charging usage" do
    reply = FakeLLM.json({tokens: [151_643, 123, 456], count: 3, max_model_len: 40_960})
    CompatSpec.with_server(reply) do |base, requests|
      GPUStackSpec.configure(GPUStackSpec.proxy(base) + "/")
      recorder = FakeOps.record

      result = tokenize("Hello Ruby")

      result.ids.should eq([151_643, 123, 456])
      result.count.should eq(3)
      result.model.should eq(GPUStackSpec::MODEL)
      result.raw.not_nil!["max_model_len"].should eq(40_960)
      FakeOps.usage(recorder).should be_empty
      requests.size.should eq(1)
      {requests.first.method, requests.first.resource}.should eq({"POST", "/cluster/model/proxy/42/tokenize"})
      requests.first.headers["Authorization"].should eq("Bearer isolated-key")
      CompatSpec.body(requests.first).should eq(JSON.parse(%({"model": "qwen3", "prompt": "Hello Ruby"})))
    end
  end

  it "rejects gateway tokenization before issuing a request" do
    CompatSpec.with_server(FakeLLM.json({tokens: [1], count: 1})) do |base, requests|
      GPUStackSpec.configure("#{base}/cluster/v1")

      expect_raises(CrystalLLM::Error, /\/model\/proxy\/ROUTE_ID\/v1/) { tokenize("Ruby") }
      requests.should be_empty
    end
  end

  it "keeps tokenization on its dialect when Responses is the configured chat protocol" do
    CompatSpec.with_server(FakeLLM.json({tokens: [123], count: 1})) do |base, requests|
      GPUStackSpec.configure(GPUStackSpec.proxy(base))
      CrystalLLM.config.gpustack_protocol = "responses"

      tokenize("Ruby").ids.should eq([123])
      requests.first.resource.should eq("/cluster/model/proxy/42/tokenize")
    end
  end

  describe "counting a conversation" do
    it "counts the conversation through the model proxy tokenizer" do
      reply = FakeLLM.json({tokens: [1, 2, 3, 4], count: 4, max_model_len: 2048})
      CompatSpec.with_server(reply) do |base, requests|
        GPUStackSpec.configure(GPUStackSpec.proxy(base))
        messages = [CrystalLLM::Message.new(role: "system", content: "Be terse."), CompatSpec.user("Hello Ruby")]

        count_tokens(messages).should eq(4)
        requests.size.should eq(1)
        requests.first.resource.should eq("/cluster/model/proxy/42/tokenize")
        requests.first.headers["Authorization"].should eq("Bearer isolated-key")
        CompatSpec.body(requests.first).should eq(JSON.parse(%({"model": "qwen3", "messages": [
          {"role": "system", "content": "Be terse."}, {"role": "user", "content": "Hello Ruby"}]})))
      end
    end

    it "includes declared tools and leaves out generation-only fields" do
      CompatSpec.with_server(FakeLLM.json({tokens: [1], count: 1})) do |base, requests|
        GPUStackSpec.configure(GPUStackSpec.proxy(base))
        tools = {"weather" => Weather.new.as(CrystalLLM::Tool)}

        count_tokens([CompatSpec.user("Hi")], tools: tools,
          schema: json_hash(%({"type": "object", "properties": {}}))).should eq(1)
        body = CompatSpec.body(requests.first)
        body.as_h.keys.sort.should eq(%w[messages model tools])
        body["tools"][0]["function"]["name"].should eq("weather")
      end
    end

    it "rejects the gateway base before issuing a request" do
      CompatSpec.with_server(FakeLLM.json({tokens: [1], count: 1})) do |base, requests|
        GPUStackSpec.configure("#{base}/cluster/v1")

        expect_raises(CrystalLLM::Error, /\/model\/proxy\/ROUTE_ID\/v1/) { count_tokens([CompatSpec.user("Ruby")]) }
        requests.should be_empty
      end
    end
  end
end
