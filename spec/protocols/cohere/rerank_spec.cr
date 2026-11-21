# ported from spec/ruby_llm/protocols/cohere/rerank_spec.rb @ ruby_llm 2.2.3.
# Fixtures are the request and response example published at
# https://docs.cohere.com/reference/rerank.

require "../cohere_helper"

private DOCUMENTS = [
  "Carson City is the capital city of the American state of Nevada.",
  "The Commonwealth of the Northern Mariana Islands is a group of islands in the Pacific Ocean.",
  "Capitalization or capitalisation in English grammar is the use of a capital letter.",
  "Washington, D.C. is the capital of the United States. It is a federal district.",
  "Capital punishment has existed in the United States since before the United States was a country.",
]

private BODY = <<-JSON
  {"results": [{"index": 3, "relevance_score": 0.999071}, {"index": 4, "relevance_score": 0.7867867},
               {"index": 0, "relevance_score": 0.32713068}],
   "id": "07734bd2-2473-4f07-94e1-0d9f0e6843cf",
   "meta": {"api_version": {"version": "2"}, "billed_units": {"search_units": 1}}}
  JSON

private def protocol
  CohereSpec.protocol(nil)
end

private def parse(& : JSON::Any ->) : CrystalLLM::Rerank
  body = JSON.parse(BODY)
  yield body
  protocol.parse_rerank_response(CohereSpec.response(body), model: "rerank-v4.0-pro", documents: DOCUMENTS)
end

private def parse : CrystalLLM::Rerank
  parse { }
end

describe CrystalLLM::Protocols::Cohere::Rerank do
  describe "#rerank_url" do
    it "posts to the v2 rerank endpoint" do
      protocol.rerank_url.should eq("v2/rerank")
    end
  end

  describe "#render_rerank_payload" do
    it "renders the query, documents, and top_n" do
      payload = protocol.render_rerank_payload("What is the capital of the United States?", DOCUMENTS,
        model: "rerank-v4.0-pro", top_n: 3)

      payload.should eq(JSON.parse({model: "rerank-v4.0-pro", query: "What is the capital of the United States?",
                                    documents: DOCUMENTS, top_n: 3}.to_json).as_h)
    end

    it "omits top_n when the caller wants every result" do
      protocol.render_rerank_payload("q", DOCUMENTS, model: "rerank-v3.5").has_key?("top_n").should be_false
    end

    it "merges provider options such as max_tokens_per_doc" do
      payload = protocol.render_rerank_payload("q", DOCUMENTS, model: "rerank-v3.5",
        provider_options: JSON.parse(%({"max_tokens_per_doc": 1024})).as_h)

      payload["max_tokens_per_doc"].should eq(1024)
    end
  end

  describe "#parse_rerank_response" do
    it "orders results by relevance" do
      rerank = parse

      rerank.results.map(&.index).should eq([3, 4, 0])
      rerank.results.first.score.should eq(0.999071)
      rerank.model.should eq("rerank-v4.0-pro")
    end

    # Cohere returns positions only, so the text comes back from the request.
    it "resolves each ranked document from the documents that were sent" do
      rerank = parse

      rerank.results.first.document.should eq(DOCUMENTS[3])
      rerank.results.last.document.should eq(DOCUMENTS[0])
    end

    it "reads the document text Cohere sends back" do
      rerank = parse { |body| body["results"][0].as_h["document"] = JSON.parse(%({"text": "returned"})) }

      rerank.results.first.document.should eq("returned")
    end

    it "reads the billed search units" do
      rerank = parse

      rerank.tokens.search_units.should eq(1)
      rerank.tokens.input.should be_nil
    end

    it "reads billed input tokens when Cohere reports them" do
      rerank = parse { |body| body["meta"].as_h["tokens"] = JSON.parse(%({"input_tokens": 42})) }

      rerank.tokens.input.should eq(42)
    end

    it "rejects a negative document index instead of wrapping to the last document" do
      expect_raises(CrystalLLM::Error, /invalid document index/) do
        parse { |body| body.as_h["results"] = JSON.parse(%([{"index": -1, "relevance_score": 0.9}])) }
      end
    end

    it "rejects an out-of-range document index instead of returning a nil document" do
      expect_raises(CrystalLLM::Error, /invalid document index/) do
        parse do |body|
          body.as_h["results"] = JSON.parse(%([{"index": #{DOCUMENTS.size}, "relevance_score": 0.9}]))
        end
      end
    end
  end

  it "reranks through the provider" do
    CohereSpec.with_server(FakeLLM.json(BODY)) do |provider, requests|
      rerank = provider.rerank("What is the capital?", DOCUMENTS, model: CohereSpec.model("rerank-v3.5"), top_n: 3)

      requests.first.resource.should eq("/v2/rerank")
      JSON.parse(requests.first.body)["top_n"].should eq(3)
      rerank.results.first.document.should eq(DOCUMENTS[3])
    end
  end
end
