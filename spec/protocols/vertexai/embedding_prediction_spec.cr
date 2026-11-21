# ported from spec/ruby_llm/protocols/vertexai/embedding_prediction_spec.rb @ ruby_llm 2.2.3.
# The jobs and the Cloud Storage objects are served by a local server. The
# live examples (embedding_prediction_live_spec.rb) are not ported.

require "../../spec_helper"
require "../../support/vertexai_provider"

private MODEL      = "text-embedding-004"
private JOB_NAME   = "projects/test-project/locations/us-central1/batchPredictionJobs/123"
private OUTPUT     = "crystal-llm-batches/test/output"
private OUTPUT_URI = "gs://#{OUTPUT}"

private def job(state : String = "JOB_STATE_SUCCEEDED", model_id : String = MODEL) : String
  {name: JOB_NAME, state: state, model: "publishers/google/models/#{model_id}",
   labels: {crystal_llm_request_count: "3"}, completionStats: {successfulCount: "4"},
   outputInfo: {gcsOutputDirectory: OUTPUT_URI}}.to_json
end

private def descriptor(provider : CrystalLLM::Provider, text : String | Array(String), model_id : String = MODEL,
                       dimensions : Int32 = 256, custom_id : String = "0") : CrystalLLM::Protocol::Payload
  payload = provider.render_embedding(text, model: VertexSpec.model(model_id), dimensions: dimensions)
  {"custom_id" => JSON::Any.new(custom_id), "model" => JSON::Any.new(model_id),
   "text" => CrystalLLM::Support::JSONValue.any(text), "payload" => JSON::Any.new(payload)}
end

# *request* with its payload changed by the block.
private def with_payload(request : CrystalLLM::Protocol::Payload, & : CrystalLLM::Protocol::Payload ->) : CrystalLLM::Protocol::Payload
  payload = CrystalLLM::Support::Utils.deep_dup(request["payload"].as_h)
  yield payload
  request.merge({"payload" => JSON::Any.new(payload)})
end

private def output(key : String, vector : Array(Float64), tokens : Int32 = 2) : String
  {key: key, predictions: [{embeddings: {values: vector, statistics: {token_count: tokens}}}], status: ""}.to_json
end

# Runs the block with the embedding protocol of a provider whose Vertex AI
# and Cloud Storage requests go to a local server answered by *router*.
private def with_embeddings(router : VertexSpec::Router = VertexSpec::Router.new,
                            & : CrystalLLM::Protocols::VertexAI::EmbeddingPrediction, CrystalLLM::Providers::VertexAI, VertexSpec::Storage, Array(TransportSpec::Request) ->) : Nil
  storage = VertexSpec::Storage.new
  storage.mount(router)
  VertexSpec.with_server(router.handler) do |provider, requests, base|
    VertexSpec.hosts["https://storage.googleapis.com"] = "#{base}/storage"
    yield CrystalLLM::Protocols::VertexAI::EmbeddingPrediction.new(provider), provider, storage, requests
  end
end

private def uploaded(storage : VertexSpec::Storage) : Array(JSON::Any)
  storage.objects.find! { |key, _| key.ends_with?("/input.jsonl") }[1].lines.map { |line| JSON.parse(line) }
end

private def submitted(requests : Array(TransportSpec::Request)) : JSON::Any
  VertexSpec.body(requests.find! { |sent| VertexSpec.path(sent).ends_with?("/batchPredictionJobs") })
end

# The results of a finished job whose output shards hold *rows*.
private def results(rows : Array(String), job_body : String = job) : Array(CrystalLLM::Batch::Result)
  found = [] of CrystalLLM::Batch::Result
  router = VertexSpec::Router.new.json("GET", /batchPredictionJobs\/123\z/, job_body)
  with_embeddings(router) do |protocol, _, storage|
    storage.objects["#{OUTPUT}/predictions_2.jsonl"] = rows.first(2).join("\n")
    storage.objects["#{OUTPUT}/errors_1.jsonl"] = rows.skip(2).join("\n")
    storage.objects["#{OUTPUT}/manifest.txt"] = "{}"
    found = protocol.batch_results(JOB_NAME)
  end
  found
end

private def vectors(result : CrystalLLM::Batch::Result) : CrystalLLM::Embedding::Vector | Array(CrystalLLM::Embedding::Vector) | Nil
  result.result.as(CrystalLLM::Embedding?).try(&.vectors)
end

describe CrystalLLM::Protocols::VertexAI::EmbeddingPrediction do
  it "uploads legacy text instances with excluded correlation keys and job-wide dimensions" do
    router = VertexSpec::Router.new.json("POST", /batchPredictionJobs\z/, job("JOB_STATE_PENDING"))
    with_embeddings(router) do |protocol, provider, storage, requests|
      request = with_payload(descriptor(provider, %w[Ruby Rails])) do |payload|
        first = payload["instances"][0].as_h
        first["task_type"] = JSON::Any.new("RETRIEVAL_DOCUMENT")
        first["title"] = JSON::Any.new("Ruby guide")
      end

      result = protocol.create_batch([request])

      uploaded(storage).should eq([
        JSON.parse(%({"content": "Ruby", "task_type": "RETRIEVAL_DOCUMENT", "title": "Ruby guide", "key": "rllm-0-0-2-a"})),
        JSON.parse(%({"content": "Rails", "key": "rllm-0-1-2-a"})),
      ])
      result["completed"].should eq(false)
      result["request_count"].should eq(3)
      body = submitted(requests)
      body["model"].should eq("projects/test-project/locations/us-central1/publishers/google/models/#{MODEL}")
      body["instanceConfig"].should eq(JSON.parse(%({"instanceType": "object", "keyField": "key"})))
      body["modelParameters"].should eq(JSON.parse(%({"outputDimensionality": 256})))
      body["labels"].should eq(JSON.parse(%({"crystal_llm_request_count": "1"})))
    end
  end

  it "renders Gemini Embedding 001 batch content and per-row task, title and dimensions" do
    router = VertexSpec::Router.new.json("POST", /batchPredictionJobs\z/, job("JOB_STATE_PENDING", "gemini-embedding-001"))
    with_embeddings(router) do |protocol, provider, storage|
      request = with_payload(descriptor(provider, "Ruby", "gemini-embedding-001")) do |payload|
        first = payload["instances"][0].as_h
        first["task_type"] = JSON::Any.new("RETRIEVAL_DOCUMENT")
        first["title"] = JSON::Any.new("Guide")
      end

      protocol.create_batch([request])

      uploaded(storage).should eq([JSON.parse(%({"key": "rllm-0-0-1-s", "request": {
        "content": {"parts": [{"text": "Ruby"}]},
        "embed_content_config": {"output_dimensionality": 256, "task_type": "RETRIEVAL_DOCUMENT", "title": "Guide"}
      }}))])
    end
  end

  it "accepts different dimensions per Gemini embedding request without applying the legacy instance transform" do
    router = VertexSpec::Router.new.json("POST", /batchPredictionJobs\z/, job(model_id: "gemini-embedding-001"))
    with_embeddings(router) do |protocol, provider, storage, requests|
      protocol.create_batch([descriptor(provider, "Ruby", "gemini-embedding-001", 128),
                             descriptor(provider, "Rails", "gemini-embedding-001", 256, "1")])

      uploaded(storage).map { |row| row.dig("request", "embed_content_config", "output_dimensionality") }
        .should eq([128, 256])
      body = submitted(requests).as_h
      body.has_key?("instanceConfig").should be_false
      body.has_key?("modelParameters").should be_false
    end
  end

  it "stages Gemini Embedding 2 arrays as independent content requests without changing synchronous input limits" do
    router = VertexSpec::Router.new.json("POST", /batchPredictionJobs\z/, job("JOB_STATE_PENDING", "gemini-embedding-2"))
    with_embeddings(router) do |protocol, provider, storage|
      protocol.create_batch([descriptor(provider, %w[Ruby Rails], "gemini-embedding-2")])

      rows = uploaded(storage)
      rows.map { |row| row["key"] }.should eq(%w[rllm-0-0-2-a rllm-0-1-2-a])
      rows.last["request"].should eq(JSON.parse(%({"content": {"parts": [{"text": "Rails"}]},
                                                   "embed_content_config": {"output_dimensionality": 256}})))
      model = VertexSpec.model("gemini-embedding-2")
      expect_raises(ArgumentError, /one text/) do
        provider.protocol_for(model, CrystalLLM::Provider::Request.new(operation: "embed")).new(provider)
          .render_embedding_payload(%w[Ruby Rails], model: model.id, dimensions: 256)
      end
    end
  end

  it "rejects mixed dimensions on legacy jobs before uploading anything" do
    with_embeddings do |protocol, provider, storage|
      expect_raises(ArgumentError, /same dimensions/) do
        protocol.create_batch([descriptor(provider, "Ruby"), descriptor(provider, "Rails", dimensions: 128)])
      end
      storage.objects.should be_empty
    end
  end

  it "rejects unsupported or mismatched requests before uploading anything" do
    with_embeddings do |protocol, provider, storage|
      request = descriptor(provider, "Ruby")

      expect_raises(CrystalLLM::Error, /not supported/) do
        protocol.create_batch([request.merge({"model" => JSON::Any.new("gemini-2.5-flash")})])
      end
      expect_raises(ArgumentError, /nonempty/) do
        protocol.create_batch([request.merge({"text" => JSON::Any.new([] of JSON::Any)})])
      end
      expect_raises(ArgumentError, /number of texts/) do
        protocol.create_batch([request.merge({"text" => CrystalLLM::Support::JSONValue.any(%w[Ruby Rails])})])
      end
      chat = {"model" => JSON::Any.new(MODEL), "payload" => JSON::Any.new(CrystalLLM::Protocol::Payload.new)}
      expect_raises(CrystalLLM::Error, /not both/) { provider.create_batch([request, chat]) }
      storage.objects.should be_empty
    end
  end

  it "rejects Gemini options it cannot translate instead of silently dropping them" do
    with_embeddings do |protocol, provider, storage|
      request = with_payload(descriptor(provider, "Ruby", "gemini-embedding-001")) do |payload|
        payload["parameters"].as_h["autoTruncate"] = JSON::Any.new(false)
      end

      expect_raises(ArgumentError, /autoTruncate/) { protocol.create_batch([request]) }
      request = with_payload(request) { |payload| payload["extra"] = JSON::Any.new(true) }
      expect_raises(ArgumentError, /extra/) { protocol.create_batch([request]) }
      storage.objects.should be_empty
    end
  end

  it "does not retry an uncertain non-idempotent submission" do
    router = VertexSpec::Router.new.json("POST", /batchPredictionJobs\z/, %({"error": {"message": "busy"}}), 503)
    with_embeddings(router) do |protocol, provider, _, requests|
      provider.config.max_retries = 3

      expect_raises(CrystalLLM::ServiceUnavailableError) { protocol.create_batch([descriptor(provider, "Ruby")]) }
      requests.count { |sent| VertexSpec.path(sent).ends_with?("/batchPredictionJobs") }.should eq(1)
    end
  end

  it "restores scalar, one-element array and multiple vectors across unordered shards" do
    found = results([
      output("rllm-2-1-2-a", [0.4, 0.5], 4),
      output("rllm-0-0-1-s", [0.1, 0.2], 1),
      output("rllm-2-0-2-a", [0.3, 0.4], 3),
      output("rllm-1-0-1-a", [0.2, 0.3], 2),
    ]).sort_by(&.index)

    found.map { |result| vectors(result) }.should eq([[0.1, 0.2], [[0.2, 0.3]], [[0.3, 0.4], [0.4, 0.5]]])
    found.map { |result| result.result.as(CrystalLLM::Embedding).tokens.input }.should eq([1, 2, 7])
    found.map { |result| result.result.as(CrystalLLM::Embedding).model }.should eq([MODEL] * 3)
  end

  it "parses the new Gemini result shape and preserves unknown usage" do
    found = results([
      %({"key": "rllm-0-0-1-s", "response": {"embedding": {"values": [0.1]}, "tokenCount": "3"}}),
      %({"key": "rllm-1-0-1-a", "response": {"embedding": {"values": [0.2]}}}),
    ], job(model_id: "gemini-embedding-001"))

    found.map { |result| vectors(result) }.should eq([[0.1], [[0.2]]])
    found.map { |result| result.result.as(CrystalLLM::Embedding).tokens.input }.should eq([3, nil])
  end

  it "fails malformed, duplicate and provider-error groups without inventing vectors" do
    found = results([output("rllm-0-0-2-a", [0.1]), output("rllm-0-0-2-a", [0.2]),
                     %({"key": "rllm-1-0-1-s", "error": {"code": 3, "message": "Invalid input"}}),
                     output("rllm-2-0-1-a", [] of Float64)])

    found.map { |result| {result.index, result.result, result.failure_status} }
      .should eq([{0, nil, "failed"}, {1, nil, "failed"}, {2, nil, "failed"}])
  end

  it "rejects missing correlation keys instead of assigning a result to the wrong request" do
    expect_raises(CrystalLLM::Error, /record key/) { results([output("unrelated", [0.1])]) }
  end

  it "keeps missing group members pending until finalization and sizes reloaded jobs by logical requests" do
    state = "JOB_STATE_RUNNING"
    router = VertexSpec::Router.new.on("GET", /batchPredictionJobs\/123\z/) { {200, job(state)} }
    with_embeddings(router) do |_, provider, storage|
      storage.objects["#{OUTPUT}/predictions_2.jsonl"] = [output("rllm-0-0-2-a", [0.1]), output("rllm-1-0-1-a", [0.2])].join("\n")
      batch = CrystalLLM::Batch.new(provider.find_batch(JOB_NAME), provider: provider)

      batch.batch_protocol.should eq("embedding_prediction")
      batch.results.map { |result| result.as(CrystalLLM::Embedding?).try(&.vectors) }.should eq([nil, [[0.2]], nil])
      batch.statuses.should eq([nil, "succeeded"])

      state = "JOB_STATE_SUCCEEDED"
      batch.refresh.results.map { |result| result.as(CrystalLLM::Embedding?).try(&.vectors) }
        .should eq([nil, [[0.2]], nil])
      batch.statuses.should eq(%w[failed succeeded failed])
    end
  end

  it "routes real staged embedding requests and delivers results through the public Batch API" do
    state = "JOB_STATE_PENDING"
    router = VertexSpec::Router.new
      .on("POST", /batchPredictionJobs\z/) { {200, job(state)} }
      .on("GET", /batchPredictionJobs\/123\z/) { {200, job(state)} }
    storage = VertexSpec::Storage.new
    storage.mount(router)
    VertexSpec.with_base(router.handler) do |base, _|
      VertexSpec.hosts["https://storage.googleapis.com"] = "#{base}/storage"
      config = VertexSpec.config(base)
      CrystalLLM.configure do |global|
        global.vertexai_project_id = config.vertexai_project_id
        global.vertexai_location = config.vertexai_location
        global.vertexai_api_base = config.vertexai_api_base
        global.vertexai_service_account_key = config.vertexai_service_account_key
        global.vertexai_batch_gcs_uri = config.vertexai_batch_gcs_uri
      end
      staged = [CrystalLLM.embed_later("Ruby", model: MODEL, provider: :vertexai, dimensions: 256),
                CrystalLLM.embed_later(["Rails"], model: MODEL, provider: :vertexai, dimensions: 256),
                CrystalLLM.embed_later(%w[Python JavaScript], model: MODEL, provider: :vertexai, dimensions: 256)]

      batch = CrystalLLM.batch(staged)

      batch.batch_protocol.should eq("embedding_prediction")
      state = "JOB_STATE_SUCCEEDED"
      storage.objects["#{OUTPUT}/out.jsonl"] = [output("rllm-2-0-2-a", [0.3]), output("rllm-0-0-1-s", [0.1]),
                                                output("rllm-1-0-1-a", [0.2]), output("rllm-2-1-2-a", [0.4])].join("\n")
      batch.refresh.results.map { |result| result.as(CrystalLLM::Embedding).vectors }
        .should eq([[0.1], [[0.2]], [[0.3], [0.4]]])
      staged.map { |request| request.result.not_nil!.vectors }.should eq([[0.1], [[0.2]], [[0.3], [0.4]]])
      batch.tokens.input.should eq(8)
    end
  end
end
