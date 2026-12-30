# ported from spec/ruby_llm/providers/vertexai/chat_completions/batches_spec.rb @ ruby_llm 2.3.0.
# The jobs and the Cloud Storage objects are served by a local server.

require "../../../spec_helper"
require "../../../support/vertexai_provider"

private MAAS = "meta/llama-3.3-70b-instruct-maas"

private def request(custom_id : String, payload : String, model : String = MAAS) : CrystalLLM::Protocol::Payload
  {"custom_id" => JSON::Any.new(custom_id), "model" => JSON::Any.new(model), "payload" => JSON.parse(payload)}
end

private def with_batches(router : VertexSpec::Router = VertexSpec::Router.new,
                         & : CrystalLLM::Protocol, VertexSpec::Storage, Array(TransportSpec::Request) ->) : Nil
  storage = VertexSpec::Storage.new
  storage.mount(router)
  VertexSpec.with_server(router.handler) do |provider, requests, base|
    VertexSpec.hosts["https://storage.googleapis.com"] = "#{base}/storage"
    yield provider.protocols["chat_completions"].new(provider), storage, requests
  end
end

private def pending_job : String
  {name: "projects/test-project/locations/us-central1/batchPredictionJobs/123", state: "JOB_STATE_PENDING"}.to_json
end

private def results(*rows) : Array(CrystalLLM::Batch::Result)
  found = [] of CrystalLLM::Batch::Result
  router = VertexSpec::Router.new.json("GET", /batchPredictionJobs\/1\z/,
    {state: "JOB_STATE_SUCCEEDED", outputInfo: {gcsOutputDirectory: "gs://crystal-llm-batches/test/out"}})
  with_batches(router) do |protocol, storage|
    storage.objects["crystal-llm-batches/test/out/predictions.jsonl"] = rows.map(&.to_json).join("\n")
    found = protocol.batch_results("1")
  end
  found
end

describe CrystalLLM::Providers::VertexAI::ChatCompletions::Batches do
  describe "#vertex_batch_request" do
    it "uses OpenAI JSONL rows for MaaS chat models" do
      router = VertexSpec::Router.new.json("POST", /batchPredictionJobs\z/, pending_job)
      with_batches(router) do |protocol, storage, requests|
        protocol.create_batch([request("2", %({"model": "#{MAAS}", "messages": [{"role": "user", "content": "Hi"}],
                                             "stream": false}))])

        JSON.parse(storage.objects.values.first).should eq(JSON.parse(%({
          "custom_id": "2", "method": "POST", "url": "/v1/chat/completions",
          "body": {"model": "#{MAAS}", "messages": [{"role": "user", "content": "Hi"}]}
        })))
        created = requests.find! { |sent| VertexSpec.path(sent).ends_with?("/batchPredictionJobs") }
        VertexSpec.body(created)["model"]
          .should eq("projects/test-project/locations/us-central1/publishers/meta/models/llama-3.3-70b-instruct-maas")
      end
    end
  end

  describe "#parse_vertex_batch_result" do
    it "parses successful chat completion responses by custom id" do
      found = results({custom_id: "2", response: {choices: [{message: {role: "assistant", content: "Hello"}}],
                                                  usage: {prompt_tokens: 2, completion_tokens: 1}, model: MAAS}})

      found.first.index.should eq(2)
      message = found.first.result.as(CrystalLLM::Message)
      message.content.should eq("Hello")
      message.model_id.should eq(MAAS)
    end

    it "fails only a row whose tool call was cut short, with its billed usage" do
      call = {id: "c", type: "function", function: {name: "f", arguments: %({"a": "trunc)}}
      rows = [] of CrystalLLM::Batch::Result
      capture_log do
        rows = results(
          {custom_id: "1", response: {choices: [{message: {role: "assistant", tool_calls: [call]},
                                                 finish_reason: "length"}],
                                      usage: {prompt_tokens: 3, completion_tokens: 2}, model: MAAS}},
          {custom_id: "2", response: {choices: [{message: {role: "assistant", content: "Hello"}}], model: MAAS}})
      end

      cut, whole = rows
      {cut.index, cut.result, cut.failure_status}.should eq({1, nil, "failed"})
      billed = cut.billed.not_nil!
      billed.tokens.input.should eq(3)
      billed.tokens.output.should eq(2)
      billed.model.should eq(MAAS)
      whole.result.as(CrystalLLM::Message).content.should eq("Hello")
    end
  end

  describe "#validate_batch_requests!" do
    it "accepts chat completion payloads" do
      router = VertexSpec::Router.new.json("POST", /batchPredictionJobs\z/, pending_job)
      with_batches(router) do |protocol|
        protocol.create_batch([request("0", %({"messages": []})), request("1", %({"messages": []}))])
      end
    end

    it "refuses anything else" do
      with_batches do |protocol|
        expect_raises(CrystalLLM::Error, "vertexai MaaS batch requests require chat completion payloads") do
          protocol.create_batch([request("0", %({"input": "hi"}))])
        end
      end
    end
  end

  describe "#vertex_batch_model_path validation" do
    it "refuses a bare model id" do
      with_batches do |protocol|
        expect_raises(CrystalLLM::Error, "vertexai MaaS batch requests require publisher/model ids") do
          protocol.create_batch([request("0", %({"messages": []}), "gemini-2.5-flash")])
        end
      end
    end
  end

  describe "#parse_vertex_batch_result envelopes" do
    it "unwraps a response body envelope" do
      found = results({custom_id: "1", response: {body: {model: MAAS,
                                                         choices: [{message: {role: "assistant", content: "Hi"}}]}}})

      found.first.index.should eq(1)
      found.first.result.as(CrystalLLM::Message).content.should eq("Hi")
    end

    it "warns and returns no message for a failed row" do
      found = [] of CrystalLLM::Batch::Result
      log = capture_log { found = results({custom_id: "5", status: {message: "quota exceeded"}}) }

      found.first.index.should eq(5)
      found.first.result.should be_nil
      log.should contain("Batch request 5 failed: quota exceeded")
    end

    it "reports the error of a failed row whose response is empty" do
      found = [] of CrystalLLM::Batch::Result
      log = capture_log do
        found = results({custom_id: "1", status: "Bad Request", response: {} of String => String})
      end

      {found.first.index, found.first.result, found.first.failure_status}.should eq({1, nil, "failed"})
      log.should contain("Batch request 1 failed: Bad Request")
    end
  end
end
