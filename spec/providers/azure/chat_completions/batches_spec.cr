# ported from spec/ruby_llm/providers/azure/chat_completions/batches_spec.rb @ ruby_llm 2.2.3
require "../../../spec_helper"
require "../../../support/azure_provider"

private def protocol : AzureSpec::ChatCompletions
  AzureSpec.chat_completions("https://example.openai.azure.com", api_key: "test")
end

describe CrystalLLM::Providers::Azure::ChatCompletions::Batches do
  it "is the batch module of the provider's chat completions" do
    CrystalLLM::Providers::Azure.protocols["chat_completions"]
      .should eq(CrystalLLM::Providers::Azure::ChatCompletionsWithBatches)
  end

  describe "#batch_endpoint" do
    it "uses Azure endpoint paths without the OpenAI /v1 prefix" do
      protocol.probe_batch_endpoint.should eq("/chat/completions")
    end
  end

  describe "#batch_create_url" do
    it "targets the resource openai/v1 batch endpoint" do
      protocol.probe_batch_create_url.should eq("https://example.openai.azure.com/openai/v1/batches")
      protocol.probe_batch_url("batch_1").should eq("https://example.openai.azure.com/openai/v1/batches/batch_1")
    end
  end

  describe "#create_batch" do
    it "rejects mixed-model batches" do
      requests = [
        AzureSpec.json({custom_id: "0", model: "gpt-5.6-luna", payload: {model: "gpt-5.6-luna", messages: [] of String}}).as_h,
        AzureSpec.json({custom_id: "1", model: "gpt-5.6-terra", payload: {model: "gpt-5.6-terra", messages: [] of String}}).as_h,
      ]

      expect_raises(CrystalLLM::Error, /one model/) { protocol.create_batch(requests) }
    end
  end

  it "creates the batch from a file it uploads under the openai/v1 base" do
    file = FakeLLM.json({id: "file_1", filename: "crystal_llm_batch.jsonl", bytes: 10, purpose: "batch"})
    batch = FakeLLM.json({id: "batch_1", status: "validating", request_counts: {total: 1, completed: 0, failed: 0}})
    AzureSpec.with_server(file, batch) do |base, requests|
      azure = AzureSpec::ChatCompletions.new(AzureSpec.provider(base), nil)
      request = AzureSpec.json({custom_id: "0", model: "gpt-5.6-luna",
                                payload: {model: "gpt-5.6-luna", messages: [{role: "user", content: "Hi"}]}}).as_h

      created = azure.create_batch([request])

      requests.map(&.resource).should eq(%w[/openai/v1/files /openai/v1/batches])
      JSON.parse(requests[1].body)["endpoint"].should eq("/chat/completions")
      requests[0].body.should contain(%("url":"/chat/completions"))
      created["id"].should eq("batch_1")
    end
  end
end
