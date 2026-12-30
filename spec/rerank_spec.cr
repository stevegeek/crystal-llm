# ported from spec/ruby_llm/rerank_spec.rb @ ruby_llm 2.3.0

require "./spec_helper"
require "./support/live_cassette"
require "./support/fake_operations"

describe CrystalLLM::Rerank do
  it "orders documents by relevance and resolves them from the request" do
    reply = FakeLLM.json({model: "rerank-1", results: [{index: 1, score: 0.9}, {index: 0, score: 0.2}],
                          usage: {input: 12, search_units: 1, cost: 0.002}})
    FakeOps.with_server(reply) do |requests|
      rerank = CrystalLLM.rerank("What is the capital of the United States?",
        ["Carson City is the capital city of the American state of Nevada.",
         "Washington, D.C. is the capital of the United States. It is a federal district."],
        model: "rerank-1", provider: :fakeops)

      rerank.results.first.document.to_s.should contain("Washington")
      (rerank.results.first.score > rerank.results.last.score).should be_true
      rerank.results.map(&.index).should eq([1, 0])
      rerank.model.should eq("rerank-1")
      rerank.raw.try(&.["model"]).should eq("rerank-1")
      {rerank.tokens.input, rerank.tokens.search_units, rerank.tokens.reported_cost}.should eq({12, 1, 0.002})
      rerank.cost.total.should eq(0.002)
      rerank.crystal_llm_usage_entries.map(&.operation).should eq(["rerank"])
      rerank.inspect.should eq(%(#<CrystalLLM::Rerank model: "rerank-1", results: 2>))
      {requests.first.method, requests.first.resource}.should eq({"POST", "/v1/rerank"})
    end
  end

  it "limits results with top_n and passes provider options" do
    FakeOps.with_server(FakeLLM.json({results: [{index: 0, score: 0.9}, {index: 2, score: 0.8}]})) do |requests|
      rerank = CrystalLLM::Rerank.rerank("ruby",
        ["Ruby is a programming language", "Paris is in France", "Rails is a Ruby framework"],
        model: "rerank-1", provider: :fakeops, top_n: 2, provider_options: {return_documents: false})

      rerank.results.size.should eq(2)
      FakeOps.body(requests.first).should eq(JSON.parse(%({"model": "rerank-1", "query": "ruby",
        "documents": ["Ruby is a programming language", "Paris is in France", "Rails is a Ruby framework"],
        "top_n": 2, "return_documents": false})))
    end
  end

  it "ranks JSON objects beside text and returns each as it was given" do
    reply = FakeLLM.json({results: [{index: 1, score: 0.9}, {index: 0, score: 0.2}]})
    FakeOps.with_server(reply) do |requests|
      rerank = CrystalLLM.rerank("ruby", ["Paris", {"title" => "Ruby", "stars" => 5}], model: "rerank-1", provider: :fakeops)

      rerank.results.map(&.document).should eq([JSON.parse(%({"title": "Ruby", "stars": 5})).as_h, "Paris"])
      rerank.results.map(&.text).should eq([nil, "Paris"])
      FakeOps.body(requests.last)["documents"].should eq(JSON.parse(%(["Paris", {"title": "Ruby", "stars": 5}])))

      CrystalLLM.rerank("ruby", [{title: "Paris"}, {title: "Ruby"}], model: "rerank-1", provider: :fakeops)
        .results.first.document.should eq({"title" => JSON::Any.new("Ruby")})
    end
  end

  it "rejects a document that is neither text nor an object before any request" do
    FakeOps.with_server(FakeLLM.json({results: [] of String})) do |requests|
      expect_raises(ArgumentError, "Reranking documents must be text or JSON objects") do
        CrystalLLM.rerank("ruby", ["Ruby", 1], model: "rerank-1", provider: :fakeops)
      end
      requests.should be_empty
    end
  end

  it "raises clearly for providers without a rerank endpoint" do
    FakeLLM.register
    CrystalLLM.config.fake_api_key = "fake-key"

    expect_raises(CrystalLLM::Error, /doesn't support reranking/) do
      CrystalLLM.rerank("query", ["doc"], model: "fake-1", provider: :fake, assume_model_exists: true)
    end
  end

  it "reports the usage it was built with" do
    result = CrystalLLM::Rerank::Result.new(index: 1, document: "doc", score: 1)
    rerank = CrystalLLM::Rerank.new(results: [result], model: "an-unknown-rerank-model", input_tokens: 3,
      search_units: 2, reported_cost: 0.5)

    rerank.results.should eq([CrystalLLM::Rerank::Result.new(index: 1, document: "doc", score: 1.0)])
    {rerank.tokens.input, rerank.tokens.search_units, rerank.cost.total}.should eq({3, 2, 0.5})
    CrystalLLM::Rerank.new(results: [result], model: "an-unknown-rerank-model").cost.total.should be_nil
  end

  it "limits results with top_n on cohere/rerank-v3.5" do
    LiveCassette.with("rerank_reranking_with_cohere_rerank-v3_5_limits_results_with_top_n", "cohere") do |context|
      rerank = context.rerank("ruby",
        ["Ruby is a programming language", "Paris is in France", "Rails is a Ruby framework"],
        model: "rerank-v3.5", provider: :cohere, top_n: 2)

      rerank.results.size.should eq(2)
    end
  end

  it "orders documents by relevance and reports the exact cost on openrouter/voyageai/rerank-2.5-lite" do
    cassette = "rerank_reranking_with_openrouter_voyageai_rerank-2_5-lite_orders_documents_by_relevance_and_reports_the_exact_cost"
    LiveCassette.with(cassette, "openrouter") do |context, requests|
      documents = ["Paris is the capital of France", "Ruby is a programming language created by Matz"]
      rerank = context.rerank("what is ruby", documents, model: "voyageai/rerank-2.5-lite", provider: :openrouter,
        assume_model_exists: true, top_n: 2)

      JSON.parse(requests.first.body).should eq(JSON.parse({
        model: "voyageai/rerank-2.5-lite", query: "what is ruby", documents: documents, top_n: 2,
      }.to_json))
      rerank.results.first.document.to_s.should contain("Ruby")
      rerank.results.first.score.should be > rerank.results.last.score
      rerank.results.map(&.index).sort!.should eq([0, 1])
      rerank.tokens.reported_cost.not_nil!.should be > 0
    end
  end
end
