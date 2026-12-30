# ported from spec/ruby_llm/protocols/chat_completions/rerank_spec.rb @ ruby_llm 2.3.0.

require "../../spec_helper"
require "../../support/openai_provider"

private DOCUMENTS = %w[doc0 doc1 doc2]

private def protocol : CrystalLLM::Providers::OpenAI::Rerank
  CrystalLLM::Providers::OpenAI::Rerank.new(OpenAISpec.provider)
end

private def parse(results : String = %([{"index": 1, "relevance_score": 0.91}, {"index": 0, "relevance_score": 0.12}]))
  body = %({"model": "voyageai/rerank-2.5-lite", "results": #{results}, "usage": {"total_tokens": 7, "cost": 0.0001}})
  protocol.parse_rerank_response(OpenAISpec.response(JSON.parse(body)), model: "voyageai/rerank-2.5-lite",
    documents: DOCUMENTS)
end

describe CrystalLLM::Protocols::ChatCompletions::Rerank do
  describe "#rerank_url" do
    it "posts to the shared rerank endpoint" do
      protocol.rerank_url.should eq("rerank")
    end
  end

  describe "#render_rerank_payload" do
    it "renders the query, the documents, and the count it was given" do
      protocol.render_rerank_payload("what", DOCUMENTS, model: "rerank-1")
        .should eq(JSON.parse(%({"model": "rerank-1", "query": "what", "documents": ["doc0", "doc1", "doc2"]})).as_h)
      protocol.render_rerank_payload("what", DOCUMENTS, model: "rerank-1", top_n: 2,
        provider_options: JSON.parse(%({"return_documents": false})).as_h)
        .should eq(JSON.parse(%({"model": "rerank-1", "query": "what", "documents": ["doc0", "doc1", "doc2"],
                                 "top_n": 2, "return_documents": false})).as_h)
    end
  end

  describe "#parse_rerank_response" do
    it "resolves each ranked document from the documents that were sent, in relevance order" do
      rerank = parse

      rerank.results.map(&.document).should eq(%w[doc1 doc0])
      rerank.results.first.score.should eq(0.91)
      rerank.model.should eq("voyageai/rerank-2.5-lite")
      rerank.tokens.input.should eq(7)
    end

    it "reads the document text the server sends back" do
      rerank = parse(%([{"index": 0, "relevance_score": 0.5, "document": {"text": "returned"}},
        {"index": 1, "relevance_score": 0.4, "document": "bare"}]))

      rerank.results.map(&.document).should eq(%w[returned bare])
    end

    it "reports the exact cost when the provider returns one" do
      parse.tokens.reported_cost.should eq(0.0001)
    end

    it "rejects a negative document index instead of wrapping to the last document" do
      expect_raises(CrystalLLM::Error, /invalid document index/) do
        parse(%([{"index": -1, "relevance_score": 0.9}]))
      end
    end

    it "rejects an out-of-range document index instead of returning a nil document" do
      expect_raises(CrystalLLM::Error, /invalid document index/) do
        parse(%([{"index": #{DOCUMENTS.size}, "relevance_score": 0.9}]))
      end
    end
  end
end
