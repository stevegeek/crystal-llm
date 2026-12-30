# ported from spec/ruby_llm/providers/vertexai/gemini/batches_spec.rb @ ruby_llm 2.3.0.
# The jobs and the Cloud Storage objects are served by a local server, so the
# private row helpers are read through the operations that use them.

require "../../../spec_helper"
require "../../../support/vertexai_provider"

private JOBS = "/v1beta1/projects/test-project/locations/us-central1/batchPredictionJobs"

private def request(custom_id : String, model : String, payload : String) : CrystalLLM::Protocol::Payload
  {"custom_id" => JSON::Any.new(custom_id), "model" => JSON::Any.new(model), "payload" => JSON.parse(payload)}
end

private def hi(custom_id : String = "0", model : String = "gemini-2.5-flash") : CrystalLLM::Protocol::Payload
  request(custom_id, model, %({"contents": [{"role": "user", "parts": [{"text": "Hi"}]}]}))
end

private def job(state : String = "JOB_STATE_SUCCEEDED", **extra) : String
  {name: "projects/test-project/locations/us-central1/batchPredictionJobs/1", state: state,
   completionStats: {successfulCount: 2},
   model: "projects/test-project/locations/us-central1/publishers/google/models/gemini-2.5-flash"}.merge(extra).to_json
end

# Runs the block with the Vertex AI Gemini batch protocol of a provider whose
# Vertex AI and Cloud Storage requests go to a local server answered by
# *router*, the storage it holds, and the requests it received.
private def with_batches(router : VertexSpec::Router = VertexSpec::Router.new,
                         & : CrystalLLM::Protocol, VertexSpec::Storage, Array(TransportSpec::Request), CrystalLLM::Providers::VertexAI ->) : Nil
  storage = VertexSpec::Storage.new
  storage.mount(router)
  VertexSpec.with_server(router.handler) do |provider, requests, base|
    VertexSpec.hosts["https://storage.googleapis.com"] = "#{base}/storage"
    yield provider.protocols["gemini"].new(provider), storage, requests, provider
  end
end

describe CrystalLLM::Providers::VertexAI::Gemini::Batches do
  it "registers as the Gemini protocol with batches" do
    CrystalLLM::Providers::VertexAI.protocols["gemini"].should eq(CrystalLLM::Providers::VertexAI::GeminiWithBatches)
    CrystalLLM::Providers::VertexAI::GeminiWithBatches.batches?.should be_true
  end

  describe "#vertex_batch_request" do
    it "adds the submission index as a request label" do
      router = VertexSpec::Router.new.json("POST", /batchPredictionJobs\z/, job("JOB_STATE_PENDING"))
      with_batches(router) do |protocol, storage|
        protocol.create_batch([request("2", "gemini-2.5-flash",
          %({"contents": [{"role": "user", "parts": [{"text": "Hi"}]}], "labels": {"existing": "label"}, "stream": false}))])

        JSON.parse(storage.objects.values.first).should eq(JSON.parse(%({"request": {
          "contents": [{"role": "user", "parts": [{"text": "Hi"}]}],
          "labels": {"existing": "label", "crystal_llm_batch_id": "2"}
        }})))
      end
    end
  end

  describe "#create_batch" do
    it "rejects mixed-model jobs" do
      with_batches do |protocol|
        expect_raises(CrystalLLM::Error, /one model/) do
          protocol.create_batch([hi("0"), hi("1", "gemini-3-flash-preview")])
        end
      end
    end

    it "requires a GCS bucket prefix" do
      with_batches do |protocol, _, requests|
        protocol.config.vertexai_batch_gcs_uri = nil

        expect_raises(CrystalLLM::ConfigurationError, /vertexai_batch_gcs_uri/) { protocol.create_batch([hi]) }
        requests.should be_empty
      end
    end

    it "uploads JSONL to GCS and creates a Vertex batch prediction job" do
      router = VertexSpec::Router.new.json("POST", /batchPredictionJobs\z/, job("JOB_STATE_PENDING"))
      with_batches(router) do |protocol, storage, requests|
        batch = protocol.create_batch([hi])

        key, content = storage.objects.first
        key.should match(/\Acrystal-llm-batches\/test\/crystal_llm_batches\/[0-9a-f]{16}\/input\.jsonl\z/)
        content.should contain("crystal_llm_batch_id")
        storage.content_types[key].should eq("application/jsonl")

        created = requests.find! { |sent| VertexSpec.path(sent) == JOBS }
        body = VertexSpec.body(created)
        body["model"].should eq("projects/test-project/locations/us-central1/publishers/google/models/gemini-2.5-flash")
        body["displayName"].as_s.should match(/\Acrystal_llm_[0-9a-f]{16}\z/)
        body["inputConfig"].should eq(JSON.parse({instancesFormat: "jsonl", gcsSource: {uris: ["gs://#{key}"]}}.to_json))
        body["outputConfig"]["predictionsFormat"].should eq("jsonl")
        body["outputConfig"]["gcsDestination"]["outputUriPrefix"].as_s
          .should eq("gs://#{key.rchop("/input.jsonl")}/output")
        batch["completed"].should eq(false)
      end
    end

    it "does not retry an uncertain submission" do
      router = VertexSpec::Router.new.json("POST", /batchPredictionJobs\z/, %({"error": {"message": "busy"}}), 503)
      with_batches(router) do |protocol, _, requests|
        expect_raises(CrystalLLM::ServiceUnavailableError) { protocol.create_batch([hi]) }
        requests.count { |sent| VertexSpec.path(sent) == JOBS }.should eq(1)
      end
    end
  end

  describe "#batch_results" do
    it "raises when the job has no GCS output URI yet" do
      router = VertexSpec::Router.new.json("GET", /batchPredictionJobs\/123\z/, %({"state": "JOB_STATE_RUNNING"}))
      with_batches(router) do |protocol|
        expect_raises(CrystalLLM::Error, /no GCS output URI/) { protocol.batch_results("123") }
      end
    end

    it "returns no rows when a failed or cancelled job has no output" do
      %w[JOB_STATE_FAILED JOB_STATE_CANCELLED JOB_STATE_EXPIRED].each do |state|
        router = VertexSpec::Router.new.json("GET", /batchPredictionJobs\/123\z/, {state: state})
        with_batches(router) do |protocol|
          protocol.batch_results("123").should be_empty
        end
      end
    end
  end

  describe "#parse_vertex_batch_result" do
    it "parses successful rows by label and reports a failed row whose status is a plain string" do
      router = VertexSpec::Router.new.json("GET", /batchPredictionJobs\/1\z/,
        job(outputInfo: {gcsOutputDirectory: "gs://crystal-llm-batches/test/output"}))
      with_batches(router) do |protocol, storage|
        storage.objects["crystal-llm-batches/test/output/predictions.jsonl"] = [
          {request:  {labels: {crystal_llm_batch_id: "1"}},
           response: {candidates: [{content: {parts: [{text: "Jupiter"}]}}], modelVersion: "gemini-2.5-flash",
                      usageMetadata: {promptTokenCount: 5, candidatesTokenCount: 3}}}.to_json,
          {request: {labels: {crystal_llm_batch_id: "0"}}, status: "Internal error occurred"}.to_json,
        ].join("\n")

        results = protocol.batch_results("1")

        results.map(&.index).should eq([1, 0])
        results[0].result.as(CrystalLLM::Message).content.should eq("Jupiter")
        results[1].result.should be_nil
        results[1].failure_status.should eq("failed")
      end
    end

    it "reports the error of a failed row whose response is empty" do
      router = VertexSpec::Router.new.json("GET", /batchPredictionJobs\/1\z/,
        job(outputInfo: {gcsOutputDirectory: "gs://crystal-llm-batches/test/output"}))
      with_batches(router) do |protocol, storage|
        storage.objects["crystal-llm-batches/test/output/predictions.jsonl"] =
          {request: {labels: {crystal_llm_batch_id: "1"}}, status: "Bad Request", response: {} of String => String}.to_json

        results = [] of CrystalLLM::Batch::Result
        log = capture_log { results = protocol.batch_results("1") }

        {results.first.index, results.first.result, results.first.failure_status}.should eq({1, nil, "failed"})
        log.should contain("Batch request 1 failed: Bad Request")
      end
    end
  end

  describe "#find_batch and #cancel_batch" do
    it "reads a job by bare id" do
      router = VertexSpec::Router.new.json("GET", /batchPredictionJobs\/1\z/, job)
      with_batches(router) do |protocol, _, requests|
        batch = protocol.find_batch("1")

        VertexSpec.path(requests.first).should eq("#{JOBS}/1")
        batch["id"].should eq("projects/test-project/locations/us-central1/batchPredictionJobs/1")
        batch["raw_status"].should eq("JOB_STATE_SUCCEEDED")
        batch["completed"].should eq(true)
        batch["request_counts"].should eq(JSON.parse(%({"successfulCount": 2})))
        batch["request_count"].should eq(2)
        batch["model"].should eq("projects/test-project/locations/us-central1/publishers/google/models/gemini-2.5-flash")
      end
    end

    it "reads a job by full resource name" do
      router = VertexSpec::Router.new.json("GET", /batchPredictionJobs\/1\z/, job)
      with_batches(router) do |protocol, _, requests|
        name = "projects/test-project/locations/us-central1/batchPredictionJobs/1"
        protocol.find_batch(name)["id"].should eq(name)
        VertexSpec.path(requests.first).should eq("/v1beta1/#{name}")
      end
    end

    it "reports a running job as incomplete" do
      router = VertexSpec::Router.new.json("GET", /batchPredictionJobs\/1\z/, job("JOB_STATE_RUNNING"))
      with_batches(router) do |protocol|
        protocol.find_batch("1")["completed"].should eq(false)
      end
    end

    it "cancels a job and reads it back" do
      router = VertexSpec::Router.new
        .json("POST", /batchPredictionJobs\/1:cancel\z/, "{}")
        .json("GET", /batchPredictionJobs\/1\z/, job)
      with_batches(router) do |protocol, _, requests|
        protocol.cancel_batch("1")["id"].should eq("projects/test-project/locations/us-central1/batchPredictionJobs/1")
        requests.map { |sent| {sent.method, VertexSpec.path(sent)} }
          .should eq([{"POST", "#{JOBS}/1:cancel"}, {"GET", "#{JOBS}/1"}])
        requests.first.body.should eq("{}")
      end
    end

    it "reads the status of a job" do
      with_batches do |protocol|
        protocol.parse_batch_status("JOB_STATE_PARTIALLY_SUCCEEDED", completed: true).should eq("succeeded")
        protocol.parse_batch_status("JOB_STATE_CANCELLED", completed: true).should eq("cancelled")
        protocol.parse_batch_status("JOB_STATE_EXPIRED", completed: true).should eq("failed")
        protocol.parse_batch_status("JOB_STATE_RUNNING", completed: false).should eq("pending")
      end
    end
  end

  describe "#batch_results over the output shards" do
    it "reads every JSONL shard the job wrote" do
      router = VertexSpec::Router.new.json("GET", /batchPredictionJobs\/1\z/,
        {outputInfo: {gcsOutputDirectory: "gs://crystal-llm-batches/test/output"}, state: "JOB_STATE_SUCCEEDED"})
      with_batches(router) do |protocol, storage|
        row = {response: {candidates: [{content: {parts: [{text: "Hello"}]}}], modelVersion: "gemini-2.5-flash"}}
        storage.objects["crystal-llm-batches/test/output/predictions.jsonl"] = "\n#{row.to_json}\n"
        storage.objects["crystal-llm-batches/test/output/manifest.txt"] = "not json"

        results = protocol.batch_results("1")

        results.size.should eq(1)
        results.first.result.as(CrystalLLM::Message).content.should eq("Hello")
      end
    end
  end
end
