# ported from spec/ruby_llm/providers/mistral/chat_completions/batches_spec.rb @ ruby_llm 2.2.3.

require "../../../spec_helper"
require "../../../support/mistral_provider"

private EMBEDDING_MODEL = "mistral-embed"

private def protocol : MistralSpec::ChatCompletions
  MistralSpec.chat_completions
end

private def request(json : String) : MistralSpec::Payload
  JSON.parse(json).as_h
end

private def parse(line) : CrystalLLM::Batch::Result
  protocol.probe_parse_batch_result(MistralSpec.json(line)).not_nil!
end

private def embedding_line(custom_id : String, rows) : NamedTuple
  {custom_id: custom_id, response: {status_code: 200, body: {model: EMBEDDING_MODEL, data: rows}}}
end

describe CrystalLLM::Providers::Mistral::ChatCompletions::Batches do
  it "is composed into the provider's chat protocol" do
    CrystalLLM::Providers::Mistral.protocols["chat_completions"].batches?.should be_true
    CrystalLLM::Providers::Mistral.protocols["conversations"].batches?.should be_false
  end

  describe "#mistral_batch_request" do
    it "moves the model to the batch job and leaves the chat body model-free" do
      formatted = protocol.probe_mistral_batch_request(request(<<-JSON))
        {
          "custom_id": "0",
          "model": "mistral-small-latest",
          "payload": {"model": "mistral-small-latest", "messages": [{"role": "user", "content": "Hi"}], "stream": false}
        }
        JSON

      formatted.should eq(request(%({"custom_id": "0", "body": {"messages": [{"role": "user", "content": "Hi"}]}})))
    end
  end

  describe "#create_batch" do
    it "sends embedding jobs to the embeddings endpoint" do
      MistralSpec.with_server(FakeLLM.json({id: "job_123", status: "QUEUED"})) do |provider, requests|
        batch = provider.create_batch([request(
          %({"custom_id": "0", "model": "mistral-embed", "payload": {"model": "mistral-embed", "input": ["Ruby"]}}))])

        batch["id"].should eq("job_123")
        batch["completed"].should eq(false)
        requests.first.method.should eq("POST")
        requests.first.resource.should eq("/v1/batch/jobs")
        JSON.parse(requests.first.body).should eq(JSON.parse(<<-JSON))
          {
            "endpoint": "/v1/embeddings",
            "model": "mistral-embed",
            "requests": [{"custom_id": "0:array", "body": {"input": ["Ruby"]}}]
          }
          JSON
      end
    end

    it "sends chat jobs to the chat completions endpoint" do
      MistralSpec.with_server(FakeLLM.json({id: "job_123", status: "QUEUED"})) do |provider, requests|
        provider.create_batch([request(<<-JSON)])
          {"custom_id": "0", "model": "mistral-small-latest", "payload": {"model": "mistral-small-latest", "messages": []}}
          JSON

        JSON.parse(requests.first.body)["endpoint"].should eq("/v1/chat/completions")
      end
    end

    it "rejects mixed chat and embedding requests" do
      requests = [
        request(%({"model": "mistral-embed", "payload": {"input": "Ruby"}})),
        request(%({"model": "mistral-embed", "payload": {"messages": []}})),
      ]

      expect_raises(CrystalLLM::Error, /cannot mix/) { protocol.create_batch(requests) }
    end

    it "rejects mixed-model jobs" do
      requests = [
        request(%({"model": "mistral-small-latest", "payload": {}})),
        request(%({"model": "mistral-large-latest", "payload": {}})),
      ]

      expect_raises(CrystalLLM::Error, /one model/) { protocol.create_batch(requests) }
    end
  end

  describe "#parse_batch_response" do
    it "marks successful jobs complete and normalizes counts" do
      attributes = protocol.probe_parse_batch_response(JSON.parse(<<-JSON))
        {
          "id": "job_123", "status": "SUCCESS", "total_requests": 2, "completed_requests": 2,
          "succeeded_requests": 2, "failed_requests": 0
        }
        JSON

      attributes.should eq(request(<<-JSON))
        {
          "id": "job_123", "raw_status": "SUCCESS", "completed": true, "request_count": 2,
          "request_counts": {"total": 2, "completed": 2, "succeeded": 2, "failed": 0}
        }
        JSON
    end

    it "leaves cancellation requests running" do
      attributes = protocol.probe_parse_batch_response(
        JSON.parse(%({"id": "job_123", "status": "CANCELLATION_REQUESTED"})))

      attributes["completed"].should eq(false)
      attributes["request_counts"].should eq(JSON.parse("{}"))
    end
  end

  describe "#parse_batch_status" do
    it "reads Mistral's terminal statuses" do
      protocol.parse_batch_status("RUNNING", completed: false).should eq("pending")
      protocol.parse_batch_status("SUCCESS", completed: true).should eq("succeeded")
      protocol.parse_batch_status("CANCELLED", completed: true).should eq("cancelled")
      protocol.parse_batch_status("FAILED", completed: true).should eq("failed")
      protocol.parse_batch_status("TIMEOUT_EXCEEDED", completed: true).should eq("failed")
    end
  end

  describe "#find_batch" do
    missing = FakeLLM.json({message: "No batch job matches"}, status: 404)

    it "retries an initial missing job while a new submission becomes visible" do
      MistralSpec.with_server(missing, FakeLLM.json({id: "job_123", status: "QUEUED"})) do |provider, requests|
        batch = provider.find_batch("job_123")

        batch["id"].should eq("job_123")
        batch["completed"].should eq(false)
        requests.map(&.resource).should eq(%w[/v1/batch/jobs/job_123 /v1/batch/jobs/job_123])
        TransportSpec.delays.should eq([0.5])
      end
    end

    it "raises when the job remains missing after bounded retries" do
      MistralSpec.with_server(missing) do |provider, requests|
        expect_raises(CrystalLLM::Error, /No batch job matches/) { provider.find_batch("job_123") }
        requests.size.should eq(3)
        TransportSpec.delays.should eq([0.5, 1.0])
      end
    end

    it "does not retry permission errors" do
      MistralSpec.with_server(FakeLLM.json({message: "Forbidden"}, status: 403)) do |provider, requests|
        expect_raises(CrystalLLM::ForbiddenError, /Forbidden/) { provider.find_batch("job_123") }
        requests.size.should eq(1)
        TransportSpec.delays.should be_empty
      end
    end
  end

  describe "#cancel_batch" do
    it "posts to the job's cancel route" do
      MistralSpec.with_server(FakeLLM.json({id: "job_123", status: "CANCELLED"})) do |provider, requests|
        batch = provider.cancel_batch("job_123")

        batch["raw_status"].should eq("CANCELLED")
        batch["completed"].should eq(true)
        requests.first.method.should eq("POST")
        requests.first.resource.should eq("/v1/batch/jobs/job_123/cancel")
      end
    end
  end

  describe "#batch_results" do
    it "reads the outputs inlined in the job" do
      reply = FakeLLM.json({id: "job_123", status: "SUCCESS", outputs: [
        {custom_id: "1", response: {status_code: 200, body: {
          model: "mistral-small-latest", choices: [{message: {role: "assistant", content: "Bonjour"}}],
        }}},
        {custom_id: "0", error: {message: "Invalid input"}},
      ]})
      MistralSpec.with_server(reply) do |provider, requests|
        results = provider.batch_results("job_123")

        results.map(&.index).should eq([1, 0])
        results.first.result.as(CrystalLLM::Message).content.should eq("Bonjour")
        results.last.failure_status.should eq("failed")
        requests.first.resource.should eq("/v1/batch/jobs/job_123?inline=true")
      end
    end
  end

  describe "#parse_batch_result" do
    it "preserves scalar and one-element array embedding shapes after reloading a job" do
      rows = [{index: 0, embedding: [0.1, 0.2]}]
      body = {model: EMBEDDING_MODEL, data: rows, usage: {prompt_tokens: 3}}
      response = {status_code: 200, body: body}

      scalar = parse({custom_id: "0", response: response})
      array = parse({custom_id: "1:array", response: response})

      [scalar.index, array.index].should eq([0, 1])
      scalar.result.as(CrystalLLM::Embedding).vectors.should eq([0.1, 0.2])
      array.result.as(CrystalLLM::Embedding).vectors.should eq([[0.1, 0.2]])
      array.result.as(CrystalLLM::Embedding).tokens.input.should eq(3)
    end

    it "keeps a failed embedding request in its original slot" do
      result = parse({custom_id: "2:array", error: {message: "Invalid input"}})

      result.index.should eq(2)
      result.result.should be_nil
      result.failure_status.should eq("failed")
    end

    it "restores embedding rows to the order their indexes name" do
      rows = [{index: 2, embedding: [0.3]}, {index: 0, embedding: [0.1]}, {index: 1, embedding: [0.2]}]

      result = parse(embedding_line("0:array", rows))

      result.index.should eq(0)
      result.result.as(CrystalLLM::Embedding).vectors.should eq([[0.1], [0.2], [0.3]])
    end

    ["[0, 0]", "[0, 2]", "[-1, 0]", "[null, 0]", %(["0", 1]), "[0.0, 1]"].each do |positions|
      it "fails only the embedding result with invalid positions #{positions}" do
        rows = JSON.parse(positions).as_a.map_with_index do |position, order|
          {"index" => position, "embedding" => MistralSpec.json([order.to_f])}
        end

        result = parse(embedding_line("0:array", rows))

        result.index.should eq(0)
        result.result.should be_nil
        result.failure_status.should eq("failed")
      end
    end

    it "fails only the embedding result with a missing position" do
      result = parse(embedding_line("0:array", [{embedding: [0.1]}, {embedding: [0.2]}]))

      result.index.should eq(0)
      result.result.should be_nil
      result.failure_status.should eq("failed")
    end

    it "parses successful chat completion results" do
      result = parse({custom_id: "1", response: {status_code: 200, body: {
        model:   "mistral-small-latest",
        choices: [{message: {role: "assistant", content: "Bonjour"}}],
        usage:   {prompt_tokens: 3, completion_tokens: 2},
      }}})

      message = result.result.as(CrystalLLM::Message)
      result.index.should eq(1)
      message.content.should eq("Bonjour")
      message.model.should eq("mistral-small-latest")
    end

    it "keeps the usage of a chat answer it could not read" do
      call = {id: "t", type: "function", function: {name: "f", arguments: %({"a":)}}
      body = {
        model: "mistral-small-latest", usage: {prompt_tokens: 70, completion_tokens: 80},
        choices: [{finish_reason: "length", message: {tool_calls: [call]}}],
      }

      result = parse({custom_id: "1", response: {status_code: 200, body: body}})

      result.failure_status.should eq("failed")
      billed = result.billed.not_nil!
      billed.tokens.input.should eq(70)
      billed.tokens.output.should eq(80)
      billed.model.should eq("mistral-small-latest")
    end

    it "fails only the request whose response is an error" do
      error = {object: "error", message: "Invalid model input", type: "invalid_request_error"}

      result = parse({id: "batch-1-1", custom_id: "1", response: {status_code: 400, body: error}, error: nil})

      result.index.should eq(1)
      result.result.should be_nil
      result.failure_status.should eq("failed")
    end
  end
end
