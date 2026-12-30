# ported from spec/ruby_llm/protocols/openrouter/batches_spec.rb @ ruby_llm 2.3.0.
# The examples that stage requests with `Chat#ask_later` submit the request
# Hashes a Batch hands its provider instead.

require "../../spec_helper"
require "../../support/openrouter_provider"
require "../../support/fake_operations"

private MODEL           = "google/gemini-3.7-flash"
private EMBEDDING_MODEL = "google/gemini-embedding-001"

private def batch_data(*, model : String, results = nil, api : String = "/v1/chat/completions",
                       status : String = "completed", count : Int32? = nil, usage = nil) : FakeLLM::Reply
  rows = results.try(&.map { |row| JSON.parse(row) })
  data = {id: "batch-ruby", status: status, endpoint: api, model: model,
          request_counts: {total: count || rows.try(&.size) || 0}, results: rows}
  FakeLLM.json(usage ? data.merge({usage: usage}) : data)
end

private def response_row(id : String, body : String) : String
  %({"custom_id": #{id.to_json}, "response": {"status_code": 200, "body": #{body}}, "error": null})
end

# An embedding answer whose rows arrive in reverse order.
private def embedding_row(id : String, vectors : Array(Array(Int32)), positions : String? = nil) : String
  indices = positions ? JSON.parse(positions).as_a : vectors.each_index.map { |index| JSON::Any.new(index.to_i64) }.to_a
  rows = vectors.zip(indices).map { |vector, index| {index: index, embedding: vector} }.reverse!
  response_row(id, {model: EMBEDDING_MODEL, data: rows, usage: {prompt_tokens: 4, cost: 0.0001}}.to_json)
end

private def chat_request(custom_id : String = "0", payload : String = %({"messages": [{"role": "user",
  "content": "Reply Ruby."}], "stream": false}), model : String = MODEL) : OpenRouterSpec::Payload
  OpenRouterSpec.json(%({"custom_id": #{custom_id.to_json}, "model": #{model.to_json}, "payload": #{payload}}))
end

private def embedding_request(custom_id : String, text : String, payload : String? = nil) : OpenRouterSpec::Payload
  payload ||= %({"model": #{EMBEDDING_MODEL.to_json}, "input": #{text}})
  OpenRouterSpec.json(%({"custom_id": #{custom_id.to_json}, "model": #{EMBEDDING_MODEL.to_json},
    "text": #{text}, "payload": #{payload}}))
end

# A batch found by its id on the server that answers with *replies*.
private def with_batch(*replies : FakeLLM::Reply, & : CrystalLLM::Batch, Array(TransportSpec::Request), CrystalLLM::Configuration ->)
  CrystalLLM::Provider.register(:openrouter, CrystalLLM::Providers::OpenRouter)
  OpenAISpec.with_base(replies.to_a) do |base, requests|
    config = OpenRouterSpec.config("#{base}/api/v1")
    batch = CrystalLLM::Batch.find("batch-ruby", provider: :openrouter, context: CrystalLLM::Context.new(config))
    yield batch, requests, config
  end
end

private def vectors(answer : CrystalLLM::Batch::Answer)
  answer.as(CrystalLLM::Embedding).vectors
end

describe CrystalLLM::Protocols::OpenRouter::Batches do
  it "is composed into the provider's chat_completions protocol" do
    CrystalLLM::Providers::OpenRouter.protocols["chat_completions"].batches?.should be_true
    CrystalLLM::Providers::OpenRouter::ChatCompletions.batches?.should be_false
    OpenRouterSpec.provider.batches?.should be_true
  end

  it "submits inline text requests in the required key order and preserves the resolved model ID" do
    OpenRouterSpec.with_server(batch_data(model: MODEL, status: "validating", count: 1)) do |provider, requests|
      batch = provider.create_batch([chat_request])

      batch["id"].should eq("batch-ruby")
      batch["raw_status"].should eq("validating")
      batch["completed"].should eq(false)
      batch["request_count"].should eq(1)
      provider.batch_status("validating", completed: false).should eq("pending")
      requests.size.should eq(1)
      requests.first.resource.should eq("/api/v1/batches")
      data = JSON.parse(requests.first.body)
      data.as_h.keys.should eq(%w[endpoint model requests])
      data["endpoint"].should eq("/v1/chat/completions")
      data["model"].should eq(MODEL)
      data["requests"][0]["custom_id"].should eq("0")
      data["requests"][0]["body"].as_h.has_key?("stream").should be_false
      data["requests"][0]["body"]["messages"][0]["content"].should eq("Reply Ruby.")
    end
  end

  it "sends a public image URL as it stands and leaves inline media to the provider" do
    CrystalLLM::Provider.register(:openrouter, CrystalLLM::Providers::OpenRouter)
    accepted = batch_data(model: MODEL, status: "validating", count: 1)
    OpenAISpec.with_base([accepted, accepted]) do |base, requests|
      context = CrystalLLM::Context.new(OpenRouterSpec.config("#{base}/api/v1"))
      ["#{base}/ruby.png", File.expand_path("../../fixtures/ruby.png", __DIR__)].each do |file|
        chat = context.chat(model: MODEL, provider: :openrouter, assume_model_exists: true)
        CrystalLLM.batch(chat.ask_later("Describe.", with: file))
      end

      urls = requests.map do |request|
        JSON.parse(request.body).dig("requests", 0, "body", "messages", 0, "content", 1, "image_url", "url").as_s
      end
      urls.first.should eq("#{base}/ruby.png")
      urls.last.should start_with("data:image/png;base64,")
      requests.map(&.resource).should eq(%w[/api/v1/batches /api/v1/batches])
    end
  end

  it "submits Responses requests to the Responses endpoint, one API per submission" do
    OpenRouterSpec.with_server(batch_data(model: MODEL, status: "validating", count: 1)) do |provider, requests|
      provider.create_batch([chat_request(payload: %({"input": [{"role": "user", "content": "Hi"}]}))])

      JSON.parse(requests.first.body)["endpoint"].should eq("/v1/responses")
      expect_raises(ArgumentError, /one API protocol per submission/) do
        provider.create_batch([chat_request, chat_request("1", %({"input": []}))])
      end
      expect_raises(ArgumentError, /chat or embedding requests/) do
        provider.create_batch([chat_request(payload: %({"prompt": "Hi"}))])
      end
      expect_raises(CrystalLLM::Error, /one model per submission/) do
        provider.create_batch([chat_request, chat_request("1", model: "other/model")])
      end
      requests.size.should eq(1)
    end
  end

  it "restores scalar and array embedding results in request and vector order" do
    rows = [embedding_row("2:array", [[5, 6], [7, 8]]), embedding_row("0", [[1, 2]]),
            embedding_row("1:array", [[3, 4]])]
    data = batch_data(model: EMBEDDING_MODEL, api: "/v1/embeddings", results: rows)

    with_batch(data) do |batch, requests, config|
      provider = OpenRouterSpec.provider(config)
      provider.create_batch([embedding_request("0", %("Ruby")), embedding_request("1", %(["Rails"])),
                             embedding_request("2", %(["AI", "Ruby"]))])
      JSON.parse(requests.last.body)["requests"].as_a.map(&.["custom_id"]).should eq(["0", "1:array", "2:array"])

      batch.results.map { |answer| vectors(answer) }.should eq(
        [[1.0, 2.0], [[3.0, 4.0]], [[5.0, 6.0], [7.0, 8.0]]])
      batch.tokens.input.should eq(12)
      batch.cost.total.not_nil!.should be_close(0.0003, 0.0000001)
    end
  end

  [%([0, 0]), %([0, 2]), %([-1, 0]), %([null, 0]), %(["0", 1]), %([0.0, 1]), %([1])].each do |positions|
    it "fails only the embedding result with invalid positions #{positions}" do
      size = JSON.parse(positions).as_a.size
      invalid = embedding_row(size == 1 ? "0" : "0:array", Array.new(size) { [1, 2] }, positions)
      rows = [invalid, embedding_row("1:array", [[3, 4], [5, 6]])]

      with_batch(batch_data(model: EMBEDDING_MODEL, api: "/v1/embeddings", results: rows)) do |batch, _requests, _config|
        batch.results.first.should be_nil
        vectors(batch.results.last).should eq([[3.0, 4.0], [5.0, 6.0]])
        batch.statuses.should eq(%w[failed succeeded])
        batch.tokens.input.should eq(4)
        batch.cost.total.should eq(0.0001)
      end
    end
  end

  it "fails only the embedding result with a missing position" do
    invalid = response_row("0", {model: EMBEDDING_MODEL, data: [{embedding: [1, 2]}],
                                 usage: {prompt_tokens: 4, cost: 0.0001}}.to_json)
    rows = [invalid, embedding_row("1", [[3, 4]])]

    with_batch(batch_data(model: EMBEDDING_MODEL, api: "/v1/embeddings", results: rows)) do |batch, _requests, _config|
      batch.results.first.should be_nil
      vectors(batch.results.last).should eq([3.0, 4.0])
      batch.statuses.should eq(%w[failed succeeded])
    end
  end

  it "normalizes Responses results and preserves per-request failures after a fresh find" do
    body = {model: MODEL, status: "completed",
            output: [{type: "message", role: "assistant", content: [{type: "output_text", text: "Ruby."}]}],
            usage: {input_tokens: 2, output_tokens: 3, cost: 0.0001}}.to_json
    rows = [%({"custom_id": "1", "response": null, "error": {"message": "Unavailable"}}), response_row("0", body)]

    with_batch(batch_data(model: MODEL, api: "/v1/responses", results: rows)) do |batch, _requests, _config|
      first = batch.results.first.as(CrystalLLM::Message)
      first.content.should eq("Ruby.")
      first.finish_reason.should eq("stop")
      first.tokens.reported_cost.should eq(0.0001)
      batch.results.last.should be_nil
      batch.statuses.should eq(%w[succeeded failed])
      batch.tokens.input.should eq(2)
      batch.tokens.output.should eq(3)
    end
  end

  it "reads Chat Completions results with the cost OpenRouter reports" do
    body = %({"model": #{MODEL.to_json}, "choices": [{"finish_reason": "stop",
      "message": {"role": "assistant", "content": "Ruby."}}],
      "usage": {"prompt_tokens": 2, "completion_tokens": 3, "cost": 0.0002}})

    with_batch(batch_data(model: MODEL, results: [response_row("0", body)])) do |batch, requests, _config|
      message = batch.results.first.as(CrystalLLM::Message)

      message.content.should eq("Ruby.")
      message.tokens.reported_cost.should eq(0.0002)
      batch.status.should eq("succeeded")
      requests.map(&.resource).uniq!.should eq(["/api/v1/batches/batch-ruby"])
    end
  end

  {
    "/v1/chat/completions" => %({"model": "m", "usage": {"prompt_tokens": 70, "completion_tokens": 80},
      "choices": [{"finish_reason": "length", "message": {"tool_calls": [
        {"id": "t", "type": "function", "function": {"name": "f", "arguments": "{\\"a\\":"}}]}}]}),
    "/v1/responses" => %({"model": "m", "usage": {"input_tokens": 70, "output_tokens": 80}, "status": "incomplete",
      "incomplete_details": {"reason": "max_output_tokens"},
      "output": [{"type": "function_call", "call_id": "c", "name": "f", "arguments": "{\\"a\\":"}]}),
  }.each do |api, body|
    it "keeps the usage of a #{api} answer it could not read" do
      with_batch(batch_data(model: "m", api: api, results: [response_row("0", body)])) do |batch, _requests, config|
        recorder = FakeOps::Recorder.new
        config.instrumenter = recorder

        batch.messages.should eq([nil] of CrystalLLM::Batch::Answer)

        usage = FakeOps.usage(recorder)
        usage.size.should eq(1)
        usage.first["status"].should eq("failed")
        usage.first["model"].should eq("m")
        tokens = usage.first["tokens"].as(CrystalLLM::Tokens)
        tokens.input.should eq(70)
        tokens.output.should eq(80)
      end
    end
  end

  it "rejects unsupported embedding options and non-text output before submitting" do
    OpenRouterSpec.with_server(batch_data(model: MODEL, status: "validating", count: 1)) do |provider, requests|
      typed = embedding_request("0", %("Ruby"),
        %({"model": #{EMBEDDING_MODEL.to_json}, "input": "Ruby", "input_type": "query"}))
      media = embedding_request("0", %("Ruby"),
        %({"model": #{EMBEDDING_MODEL.to_json}, "input": [{"content": [{"type": "text", "text": "Ruby"}]}]}))
      audio = chat_request(payload: %({"messages": [], "modalities": ["text", "audio"]}))

      expect_raises(ArgumentError, /text only/) { provider.create_batch([typed]) }
      expect_raises(ArgumentError, /text only/) { provider.create_batch([media]) }
      expect_raises(ArgumentError, /text only/) { provider.create_batch([audio]) }
      requests.should be_empty
    end
  end

  it "keeps missing results pending and rejects duplicate IDs and unavailable cancellation" do
    pending = batch_data(model: MODEL, status: "in_progress", count: 2)
    rows = [embedding_row("0", [[1, 2]]), embedding_row("0", [[3, 4]])]
    duplicates = batch_data(model: EMBEDDING_MODEL, results: rows, api: "/v1/embeddings")

    with_batch(pending, pending, duplicates) do |batch, _requests, _config|
      batch.results.should eq([nil, nil] of CrystalLLM::Batch::Answer)
      batch.status.should eq("pending")
      expect_raises(CrystalLLM::Error, /does not expose batch cancellation/) { batch.cancel }
      expect_raises(CrystalLLM::Error, "Duplicate batch result index: 0") { batch.results }
    end
  end

  it "does not repeat a submission whose outcome is uncertain" do
    reply = FakeLLM.json(%({"error": {"message": "Unavailable"}}), status: 502)

    OpenAISpec.with_base([reply]) do |base, requests|
      config = OpenRouterSpec.config("#{base}/api/v1")
      config.max_retries = 2

      expect_raises(CrystalLLM::Error, /Unavailable/) do
        OpenRouterSpec.provider(config).create_batch([chat_request])
      end
      requests.size.should eq(1)
    end
  end

  it "uses the reported aggregate invoice without assigning that amount to individual results" do
    data = batch_data(model: EMBEDDING_MODEL, api: "/v1/embeddings", results: [embedding_row("0", [[1, 2]])],
      usage: {cost: 0.00004, prompt_tokens: 99})

    with_batch(data) do |batch, _requests, _config|
      batch.reported_cost.should be_a(CrystalLLM::Cost)
      batch.cost.total.should eq(0.00004)
      batch.results.first.as(CrystalLLM::Embedding).cost.total.should eq(0.0001)
      batch.tokens.input.should eq(4)
    end
  end
end
