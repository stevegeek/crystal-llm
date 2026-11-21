# ported from spec/ruby_llm/tokenization_spec.rb @ ruby_llm 2.2.3

require "./spec_helper"
require "./support/fake_operations"

describe CrystalLLM::Tokenization do
  it "keeps token IDs apart from what it was given and preserves the provider response" do
    ids = [1, 2]
    raw = {"token_strings" => ["Hello", " Ruby"]}
    result = CrystalLLM::Tokenization.new(ids: ids, model: "tokenizer-1", raw: raw)
    ids << 3

    result.ids.should eq([1_i64, 2_i64])
    result.count.should eq(2)
    result.raw.should eq(JSON.parse(%({"token_strings": ["Hello", " Ruby"]})))
    result.inspect.should eq(%(#<CrystalLLM::Tokenization model: "tokenizer-1", count: 2>))
  end

  it "uses the context configuration and does not record generation usage" do
    FakeOps.with_server(FakeLLM.json({ids: [42]})) do |requests|
      config = CrystalLLM.config.dup
      config.fakeops_api_key = "isolated-key"
      config.default_model = "context-model"
      recorder = FakeOps::Recorder.new
      config.instrumenter = recorder

      result = CrystalLLM.tokenize("Ruby", provider: :fakeops, context: CrystalLLM::Context.new(config))

      result.ids.should eq([42_i64])
      result.model.should eq("context-model")
      requests.first.headers["Authorization"].should eq("Bearer isolated-key")
      FakeOps.body(requests.first).should eq(JSON.parse(%({"model": "context-model", "text": "Ruby"})))
      FakeOps.usage(recorder).should be_empty
      event = recorder.event("tokenization.crystal_llm")
      {event.payload["model"], event.payload["provider"]}.should eq({"context-model", "fakeops"})
      event.payload["result"].as(CrystalLLM::Tokenization).should be(result)
    end
  end

  it "tokenizes text with the default model through the public API" do
    FakeOps.with_server(FakeLLM.json({ids: [1, 2, 3]})) do |requests|
      CrystalLLM.config.default_model = "default-chat"

      result = CrystalLLM::Tokenization.tokenize("Ruby makes AI useful.", provider: :fakeops)

      {result.model, result.count, result.ids}.should eq({"default-chat", 3, [1_i64, 2_i64, 3_i64]})
      result.raw.should eq(JSON.parse(%({"ids": [1, 2, 3]})))
      {requests.first.method, requests.first.resource}.should eq({"POST", "/v1/tokenize"})
    end
  end

  it "rejects providers without a text tokenizer before a request" do
    FakeLLM.register
    CrystalLLM.config.fake_api_key = "fake-key"

    expect_raises(CrystalLLM::Error, /doesn't support text tokenization/) do
      CrystalLLM.tokenize("Ruby", model: "fake-1", provider: :fake, assume_model_exists: true)
    end
  end
end
