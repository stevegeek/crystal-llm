# ported from spec/ruby_llm/providers/openai_rerank_spec.rb @ ruby_llm 2.3.0.

require "../spec_helper"
require "../support/openai_provider"

private DOCUMENTS = ["Paris is the capital of France.", "Crystal is a programming language."]

private def rerank_on(provider : CrystalLLM::Providers::OpenAI) : CrystalLLM::Rerank
  provider.rerank("what is crystal", DOCUMENTS, model: OpenAISpec.model("bge-reranker-v2-m3"))
end

describe CrystalLLM::Providers::OpenAI do
  [nil, "responses", "chat_completions"].each do |chat_protocol|
    it "reranks on an OpenAI-compatible server with openai_protocol #{chat_protocol.inspect}" do
      reply = FakeLLM.json({results: [{index: 1, relevance_score: 0.98}, {index: 0, relevance_score: -10.2}]})

      OpenAISpec.with_base([reply]) do |base, requests|
        config = OpenAISpec.config("#{base}/v1")
        config.openai_protocol = chat_protocol

        rerank = rerank_on(OpenAISpec.provider(config))

        rerank.results.map { |result| {result.index, result.document, result.score} }
          .should eq([{1, DOCUMENTS[1], 0.98}, {0, DOCUMENTS[0], -10.2}])
        requests.size.should eq(1)
        requests.first.resource.should eq("/v1/rerank")
        JSON.parse(requests.first.body).should eq(JSON.parse(
          {model: "bge-reranker-v2-m3", query: "what is crystal", documents: DOCUMENTS}.to_json))
      end
    end
  end

  it "refuses to rerank on OpenAI itself, which has no rerank endpoint" do
    [nil, "https://api.openai.com/v1", "https://eu.api.openai.com/v1", "https://api.openai.com./v1"].each do |api_base|
      expect_raises(CrystalLLM::Error, /OpenAI doesn't support reranking.*openai_api_base/) do
        rerank_on(OpenAISpec.provider(OpenAISpec.config(api_base)))
      end
    end
  end
end
