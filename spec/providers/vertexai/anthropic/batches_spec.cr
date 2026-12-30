# ported from spec/ruby_llm/providers/vertexai/anthropic/batches_spec.rb @ ruby_llm 2.3.0.
# The jobs and the Cloud Storage objects are served by a local server.

require "../../../spec_helper"
require "../../../support/vertexai_provider"

private def request(custom_id : String, payload : String) : CrystalLLM::Protocol::Payload
  {"custom_id" => JSON::Any.new(custom_id), "model" => JSON::Any.new("claude-haiku-4-5"), "payload" => JSON.parse(payload)}
end

private def with_batches(router : VertexSpec::Router = VertexSpec::Router.new, location : String = "us-central1",
                         & : CrystalLLM::Protocol, VertexSpec::Storage, Array(TransportSpec::Request) ->) : Nil
  storage = VertexSpec::Storage.new
  storage.mount(router)
  VertexSpec.with_server(router.handler, location) do |provider, requests, base|
    VertexSpec.hosts["https://storage.googleapis.com"] = "#{base}/storage"
    yield provider.protocols["anthropic"].new(provider), storage, requests
  end
end

private def pending_job : String
  {name: "projects/test-project/locations/us-central1/batchPredictionJobs/123", state: "JOB_STATE_PENDING"}.to_json
end

describe CrystalLLM::Providers::VertexAI::Anthropic::Batches do
  describe "#vertex_batch_request" do
    it "wraps Anthropic payloads in request rows" do
      router = VertexSpec::Router.new.json("POST", /batchPredictionJobs\z/, pending_job)
      with_batches(router) do |protocol, storage|
        protocol.create_batch([request("1", %({"messages": [{"role": "user", "content": "Hi"}],
                                             "anthropic_version": "vertex-2023-10-16", "stream": false}))])

        JSON.parse(storage.objects.values.first).should eq(JSON.parse(%({"custom_id": "1", "request": {
          "messages": [{"role": "user", "content": "Hi"}], "anthropic_version": "vertex-2023-10-16"
        }})))
      end
    end
  end

  it "leaves the thinking block binding out of a row, which cannot send the beta for it" do
    router = VertexSpec::Router.new.json("POST", /batchPredictionJobs\z/, pending_job)
    with_batches(router) do |protocol, storage|
      protocol.create_batch([request("1", %({"messages": [{"role": "user", "content": "Hi"}],
        "thinking": {"type": "adaptive", "block_binding": {"prefix_mismatch_behavior": "drop_block"}}}))])

      JSON.parse(storage.objects.values.first)["request"].should eq(JSON.parse(%({
        "messages": [{"role": "user", "content": "Hi"}], "thinking": {"type": "adaptive"}})))
    end
  end

  describe "#create_batch" do
    it "uses the Anthropic publisher model path" do
      router = VertexSpec::Router.new.json("POST", /batchPredictionJobs\z/, pending_job)
      with_batches(router) do |protocol, _, requests|
        protocol.create_batch([request("0", %({"messages": [{"role": "user", "content": "Hi"}]}))])

        created = requests.find! { |sent| VertexSpec.path(sent).ends_with?("/batchPredictionJobs") }
        VertexSpec.body(created)["model"]
          .should eq("projects/test-project/locations/us-central1/publishers/anthropic/models/claude-haiku-4-5")
      end
    end

    it "requires a regional endpoint" do
      with_batches(location: "global") do |protocol|
        expect_raises(CrystalLLM::ConfigurationError, /regional/) do
          protocol.create_batch([request("0", %({"messages": []}))])
        end
      end
    end

    it "requires Anthropic message payloads" do
      with_batches do |protocol|
        expect_raises(CrystalLLM::Error, "vertexai Anthropic batch requests require Anthropic message payloads") do
          protocol.create_batch([request("0", %({"input": "Hi"}))])
        end
      end
    end
  end

  describe "#parse_vertex_batch_result" do
    it "parses successful Anthropic responses by custom id" do
      router = VertexSpec::Router.new.json("GET", /batchPredictionJobs\/1\z/,
        {state: "JOB_STATE_SUCCEEDED", outputInfo: {gcsOutputDirectory: "gs://crystal-llm-batches/test/out"}})
      with_batches(router) do |protocol, storage|
        storage.objects["crystal-llm-batches/test/out/predictions.jsonl"] = [
          {custom_id: "1", response: {content: [{type: "text", text: "Hello"}],
                                      usage: {input_tokens: 2, output_tokens: 1}, model: "claude-haiku-4-5"}}.to_json,
          {custom_id: "0", status: {message: "overloaded"}}.to_json,
        ].join("\n")

        results = protocol.batch_results("1")

        results.map(&.index).should eq([1, 0])
        message = results[0].result.as(CrystalLLM::Message)
        message.content.should eq("Hello")
        message.model_id.should eq("claude-haiku-4-5")
        results[1].failure_status.should eq("failed")
      end
    end

    it "reports the error of a failed row whose response is empty, and the row error of one whose status has no message" do
      router = VertexSpec::Router.new.json("GET", /batchPredictionJobs\/1\z/,
        {state: "JOB_STATE_SUCCEEDED", outputInfo: {gcsOutputDirectory: "gs://crystal-llm-batches/test/out"}})
      with_batches(router) do |protocol, storage|
        storage.objects["crystal-llm-batches/test/out/predictions.jsonl"] = [
          %({"custom_id": "1", "status": "Bad Request", "response": {}}),
          %({"custom_id": "2", "status": {}, "error": {"message": "quota exceeded"}, "response": {}}),
        ].join("\n")

        log = capture_log do
          protocol.batch_results("1").map { |result| {result.index, result.failure_status} }
            .should eq([{1, "failed"}, {2, "failed"}])
        end

        log.should contain("Batch request 1 failed: Bad Request")
        log.should contain("Batch request 2 failed: quota exceeded")
      end
    end
  end
end
