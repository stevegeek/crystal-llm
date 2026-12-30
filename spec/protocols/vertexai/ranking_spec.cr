# ported from spec/ruby_llm/protocols/vertexai/ranking_spec.rb @ ruby_llm 2.3.0. The
# Discovery Engine is a local server. Not ported: the live example.

require "../../spec_helper"
require "../../support/vertexai_provider"

private MODEL     = "semantic-ranker-default-004"
private DOCUMENTS = ["Bananas are fruit.", "Ruby is a programming language."]
private ENDPOINT  = "/discovery/v1/projects/ranking-project/locations/global/rankingConfigs/default_ranking_config:rank"

# Runs the block with a provider whose Discovery Engine requests go to a
# local server answering with *status* and *body*, and the requests it
# received.
private def with_ranking(body : String, status : Int32 = 200,
                         & : CrystalLLM::Providers::VertexAI, Array(TransportSpec::Request), String ->) : Nil
  handler = ->(context : HTTP::Server::Context, _request : TransportSpec::Request) do
    VertexSpec.reply(context, body, status)
  end
  VertexSpec.with_server(handler) do |provider, requests, base|
    provider.config.vertexai_project_id = "ranking-project"
    provider.config.vertexai_ranking_api_base = "#{base}/discovery/v1"
    provider.config.max_retries = 0
    yield provider, requests, base
  end
end

private def rerank(provider : CrystalLLM::Providers::VertexAI, query : String = "Ruby",
                   documents : CrystalLLM::Rerank::Documents = DOCUMENTS, *, top_n : Int32? = nil,
                   provider_options : CrystalLLM::Protocol::Payload = CrystalLLM::Protocol::Payload.new) : CrystalLLM::Rerank
  provider.rerank(query, documents, model: CrystalLLM::Model.default(MODEL, "vertexai"), top_n: top_n,
    provider_options: provider_options)
end

describe CrystalLLM::Protocols::VertexAI::Ranking do
  it "uses Discovery Engine with existing credentials and correlates records that omit their original text" do
    with_ranking(%({"records": [{"id": "1", "score": 0.9876}]})) do |provider, requests|
      result = rerank(provider, "Ruby language", top_n: 1,
        provider_options: CrystalLLM::Support::JSONValue.object(ignoreRecordDetailsInResponse: true))

      requests.size.should eq(1)
      VertexSpec.path(requests.first).should eq(ENDPOINT)
      requests.first.headers["Authorization"].should eq("Bearer test-token")
      requests.first.headers["X-Goog-User-Project"].should eq("ranking-project")
      VertexSpec.body(requests.first).should eq(JSON.parse({
        model: MODEL, query: "Ruby language", topN: 1, ignoreRecordDetailsInResponse: true,
        records: [{id: "0", content: DOCUMENTS.first}, {id: "1", content: DOCUMENTS.last}],
      }.to_json))
      first = result.results.first
      first.index.should eq(1)
      first.document.should eq(DOCUMENTS.last)
      first.score.should eq(0.9876)
      result.raw.should eq(JSON.parse(%({"records": [{"id": "1", "score": 0.9876}]})))
      result.model.should eq(MODEL)
      result.tokens.to_h.should be_empty
      result.cost.total.should be_nil
      result.crystal_llm_usage_entries.map(&.status).should eq(["succeeded"])
    end
  end

  it "honors a separate endpoint and ranking resource while retaining provider result order" do
    with_ranking(%({"records": [{"id": "1", "score": 0.9}, {"id": "0", "score": 0.0}]})) do |provider, requests, base|
      provider.config.vertexai_ranking_api_base = "#{base}/proxy/v1"
      provider.config.vertexai_ranking_config = "projects/ranking-project/locations/eu/rankingConfigs/custom"

      result = rerank(provider)

      result.results.map(&.index).should eq([1, 0])
      result.results.map(&.document).should eq(DOCUMENTS.reverse)
      result.results.last.score.should eq(0.0)
      VertexSpec.path(requests.first).should eq("/proxy/v1/projects/ranking-project/locations/eu/rankingConfigs/custom:rank")
    end
  end

  it "preserves service-disabled errors instead of returning empty results or fabricated usage" do
    body = {error: {code: 403, message: "Discovery Engine API is disabled", status: "PERMISSION_DENIED"}}.to_json
    with_ranking(body, 403) do |provider|
      expect_raises(CrystalLLM::ForbiddenError, /Discovery Engine API is disabled/) { rerank(provider) }
    end
  end

  it "rejects documents its records cannot carry before HTTP" do
    with_ranking(%({"records": []})) do |provider, requests|
      document = CrystalLLM::Support::JSONValue.object(title: "Ruby")
      expect_raises(ArgumentError, "Vertex AI Search reranking documents must be text") do
        rerank(provider, documents: ["Ruby", document] of CrystalLLM::Rerank::Document)
      end
      requests.should be_empty
    end
  end

  it "leaves document counts, empty text, and top_n to Vertex AI Search" do
    with_ranking(%({"records": []})) do |provider, requests|
      rerank(provider, "", Array.new(1001, ""), top_n: 0)

      VertexSpec.body(requests.first)["topN"].should eq(0)
      VertexSpec.body(requests.first)["records"].as_a.size.should eq(1001)
    end
  end

  it "rejects document ids that do not map back onto the documents" do
    [%("2"), %("-1"), %("01"), "1"].each do |id|
      with_ranking(%({"records": [{"id": #{id}, "score": 0.8}]})) do |provider|
        expect_raises(CrystalLLM::Error, /invalid document id/) { rerank(provider) }
      end
    end
  end

  it "rejects a document id returned twice" do
    with_ranking(%({"records": [{"id": "0", "score": 0.9}, {"id": "0", "score": 0.8}]})) do |provider|
      expect_raises(CrystalLLM::Error, /duplicate document id/) { rerank(provider) }
    end
  end

  it "keeps the Vertex AI endpoint for everything else" do
    with_ranking(%({"records": []})) do |provider|
      provider.config.vertexai_api_base = nil
      provider.api_base.should eq("https://us-central1-aiplatform.googleapis.com/v1beta1")
    end
  end
end
