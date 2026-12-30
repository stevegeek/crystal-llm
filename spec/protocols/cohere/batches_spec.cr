# ported from spec/ruby_llm/protocols/cohere/batches_spec.rb @ ruby_llm 2.3.0.

require "../cohere_helper"

private MODEL           = "command-a-03-2025"
private EMBEDDING_MODEL = "embed-v4.0"

# Stands in for the datasets Cohere stores batch input and results in, as
# ruby_llm's spec does with a double.
private class SpecDatasets < CrystalLLM::Protocols::Cohere::Datasets
  class_property rows = [] of JSON::Any
  class_getter uploads = [] of {String, String?, String?}

  def upload(file : FileSource, *, filename : String? = nil, purpose : String? = nil,
             expires_in : Int64? = nil, uri : String? = nil, content_type : String? = nil,
             provider_options : Payload = Payload.new) : CrystalLLM::UploadedFile
    content = case file
              when IO                     then file.gets_to_end
              when CrystalLLM::Attachment then file.content.to_s
              else                             raise ArgumentError.new("Batch input is uploaded from memory")
              end
    @@uploads << {content, filename, purpose}
    stored
  end

  def wait_for_validation(id : String) : CrystalLLM::UploadedFile
    stored
  end

  def records(file : CrystalLLM::UploadedFile) : Array(JSON::Any)
    @@rows
  end

  private def stored : CrystalLLM::UploadedFile
    CrystalLLM::UploadedFile.new(id: "dataset_input", provider: "cohere", status: "validated")
  end
end

private class SpecCohere < CrystalLLM::Protocols::Cohere
  private def datasets : CrystalLLM::Protocols::Cohere::Datasets
    @datasets ||= SpecDatasets.new(@provider)
  end

  def result_for(row : JSON::Any, model : String) : CrystalLLM::Batch::Result
    parse_batch_result(row, parser: self, model: model)
  end
end

private class SpecCohereProvider < CrystalLLM::Providers::Cohere
  protocol :cohere, SpecCohere
  protocol :files, SpecDatasets
end

Spec.before_each do
  SpecDatasets.rows = [] of JSON::Any
  SpecDatasets.uploads.clear
end

private def batch_data(model : String, count : Int32, status : String = "BATCH_STATUS_COMPLETED", **changes) : String
  {batch: {id: "batch_ruby", model: model, status: status, input_dataset_id: "dataset_input",
           output_dataset_id: "dataset_output", num_records: count, num_successful_records: count,
           num_failed_records: 0}.merge(changes)}.to_json
end

private def embedding_row(id : String, vectors, tokens : Int32) : JSON::Any
  JSON.parse({custom_id: id, error: "", body: {embeddings: {float: vectors},
                                               meta: {billed_units: {input_tokens: tokens}}}}.to_json)
end

private def rows(text : String) : Array(JSON::Any)
  JSON.parse(text).as_a
end

# Runs a server answering with *replies*, with the global configuration and
# the registered provider pointed at it.
private def with_cohere(*replies : FakeLLM::Reply, max_retries : Int32 = 1,
                        & : SpecCohereProvider, Array(TransportSpec::Request) ->) : Nil
  CohereSpec.with_base(replies.to_a) do |base, requests|
    CrystalLLM.configure do |config|
      config.cohere_api_key = "test"
      config.cohere_api_base = base
      config.max_retries = max_retries
      config.retry_interval = 0.0
      config.retry_interval_randomness = 0.0
    end
    CrystalLLM::Provider.register(:cohere, SpecCohereProvider)
    yield SpecCohereProvider.new(CrystalLLM.config), requests
  end
end

private def protocol(provider = SpecCohereProvider.new(CohereSpec.config)) : SpecCohere
  SpecCohere.new(provider)
end

private def request(text : String) : CrystalLLM::Protocol::Payload
  JSON.parse(text).as_h
end

private ANSWERED = %({"finish_reason": "COMPLETE",
  "message": {"role": "assistant", "content": [{"type": "text", "text": "Hi."}]},
  "usage": {"tokens": {"input_tokens": 12, "output_tokens": 7}}})

describe CrystalLLM::Protocols::Cohere::Batches do
  it "preserves scalar and array embeddings across a fresh Batch.find and out-of-order output" do
    SpecDatasets.rows = [embedding_row("2:array", [[5, 6], [7, 8]], 4), embedding_row("0", [[1, 2]], 2),
                         embedding_row("1:array", [[3, 4]], 3)]
    response = FakeLLM.json(batch_data(EMBEDDING_MODEL, 3))

    with_cohere(response) do |_provider, requests|
      texts = ["one", ["two"], %w[three four]] of String | Array(String)
      embeddings = texts.map { |text| CrystalLLM.embed_later(text, model: EMBEDDING_MODEL, provider: :cohere) }

      batch = CrystalLLM.batch(embeddings)
      vectors = batch.results.map(&.as(CrystalLLM::Embedding).vectors)
      vectors.should eq([[1.0, 2.0], [[3.0, 4.0]], [[5.0, 6.0], [7.0, 8.0]]])
      embeddings.map(&.result).should eq(batch.results)

      restored = CrystalLLM::Batch.find(batch.id, provider: :cohere)
      restored.results.map(&.as(CrystalLLM::Embedding).vectors).should eq(vectors)
      restored.tokens.input.should eq(9)
      restored.statuses.should eq(%w[succeeded succeeded succeeded])

      content, filename, purpose = SpecDatasets.uploads.first
      lines = content.lines.map { |line| JSON.parse(line) }
      purpose.should eq("batch-embed-v2-input")
      filename.should eq("crystal-llm-batch.jsonl")
      lines.map(&.["custom_id"].as_s).should eq(["0", "1:array", "2:array"])
      lines.first["body"]["texts"].should eq(JSON.parse(%(["one"])))
      requests.first.resource.should eq("/v2/batches")
      JSON.parse(requests.first.body).should eq(JSON.parse(
        %({"name": "crystal-llm-batch", "input_dataset_id": "dataset_input", "model": "embed-v4.0"})))
    end
  end

  it "collects typed messages and individual failures with provider usage and returned tool calls" do
    body = %({"finish_reason": "TOOL_CALL",
      "message": {"role": "assistant", "content": [{"type": "text", "text": "Checking."}],
        "tool_calls": [{"id": "call_weather", "type": "function",
          "function": {"name": "weather", "arguments": "{\\"city\\":\\"Berlin\\"}"}}]},
      "usage": {"tokens": {"input_tokens": 12, "output_tokens": 7}}})
    SpecDatasets.rows = rows(%([{"custom_id": "1", "error": "Invalid request", "body": null},
                                {"custom_id": "0", "error": "", "body": #{body}}]))
    response = FakeLLM.json(batch_data(MODEL, 2, num_successful_records: 1, num_failed_records: 1))

    with_cohere(response) do |_provider, _requests|
      batch = CrystalLLM::Batch.find("batch_ruby", provider: :cohere)
      message = batch.results.first.as(CrystalLLM::Message)

      message.content.should eq("Checking.")
      message.model.should eq(MODEL)
      message.finish_reason.should eq("tool_calls")
      message.tool_calls.size.should eq(1)
      message.tool_calls.values.first.name.should eq("weather")
      message.tool_calls.values.first.provider_call_id.should eq("call_weather")
      message.tool_calls.values.first.arguments.should eq({"city" => JSON::Any.new("Berlin")})
      message.tokens.input.should eq(12)
      message.tokens.output.should eq(7)
      batch.results.last.should be_nil
      batch.statuses.should eq(%w[succeeded failed])
      batch.request_counts.should eq(JSON.parse(%({"total": 2, "succeeded": 1, "failed": 1})).as_h)
    end
  end

  it "counts a generation that ended in an error as a failed request" do
    failed = %({"finish_reason": "ERROR", "message": {"role": "assistant", "content": []}})
    SpecDatasets.rows = rows(%([{"custom_id": "0", "error": "", "body": #{failed}},
                                {"custom_id": "1", "error": "", "body": #{ANSWERED}}]))

    with_cohere(FakeLLM.json(batch_data(MODEL, 2))) do |_provider, _requests|
      batch = CrystalLLM::Batch.find("batch_ruby", provider: :cohere)

      batch.results.map { |message| message.as?(CrystalLLM::Message).try(&.content) }.should eq([nil, "Hi."])
      batch.statuses.should eq(%w[failed succeeded])
    end
  end

  it "reads the results of a batch whose model is missing from the registry" do
    fine_tune = "#{MODEL}-ft-acme"
    SpecDatasets.rows = rows(%([{"custom_id": "0", "error": "", "body": #{ANSWERED}}]))

    with_cohere(FakeLLM.json(batch_data(fine_tune, 1))) do |provider, _requests|
      results = protocol(provider).batch_results("batch_ruby")

      results.size.should eq(1)
      results.first.index.should eq(0)
      message = results.first.result.as(CrystalLLM::Message)
      message.content.should eq("Hi.")
      message.model.should eq(fine_tune)
      message.tokens.input.should eq(12)
      message.tokens.output.should eq(7)
    end
  end

  it "normalizes batch-only tool, image and thinking fields without changing a chat render" do
    body = %({"model": "#{MODEL}",
      "messages": [{"role": "user", "content": [{"type": "image_url",
                                                  "image_url": {"url": "https://example.test/ruby.png"}}]},
                   {"role": "tool", "content": "Sunny", "tool_call_id": "call_weather"},
                   {"role": "assistant", "tool_calls": []}],
      "tools": [{"type": "function", "function": {"name": "weather", "parameters": {"type": "object"}}}],
      "thinking": {"type": "enabled", "token_budget": 512}, "stream": false})
    given = request(%({"custom_id": "0", "model": "#{MODEL}", "payload": #{body}}))

    rendered = protocol.render_batch_request(given, type: "batch-chat-v2-input")

    rendered["custom_id"].should eq("0")
    rendered = rendered["body"]
    rendered["reasoning"].should eq(true)
    rendered["thinking_budget"].should eq(512)
    rendered.as_h.has_key?("thinking").should be_false
    rendered.as_h.has_key?("model").should be_false
    rendered.as_h.has_key?("stream").should be_false
    rendered["messages"][0]["content"][0]["image_url"].should eq("https://example.test/ruby.png")
    rendered["messages"][1]["content"].should eq(JSON.parse(%([{"type": "text", "text": "Sunny"}])))
    rendered["messages"][2]["content"].raw.should be_nil
    rendered["tools"][0]["function"]["parameters"].should eq(%({"type":"object"}))
    given["payload"].should eq(JSON.parse(body))
  end

  it "turns a disabled thinking setting into the batch reasoning flag" do
    given = request(%({"custom_id": "0", "payload": {"messages": [], "thinking": {"type": "disabled"}}}))

    rendered = protocol.render_batch_request(given, type: "batch-chat-v2-input")["body"]

    rendered["reasoning"].should eq(false)
    rendered.as_h.has_key?("thinking_budget").should be_false
  end

  it "rejects content the batch schema has no place for" do
    given = request(%({"custom_id": "0", "payload": {"messages": [
      {"role": "tool", "content": [{"type": "document", "document": {"id": "a"}}]}]}}))

    expect_raises(ArgumentError, /do not support document content/) do
      protocol.render_batch_request(given, type: "batch-chat-v2-input")
    end
  end

  it "rejects options absent from the batch schema before creating any dataset" do
    given = request(%({"custom_id": "0", "model": "#{MODEL}",
      "payload": {"messages": [], "response_format": {"type": "json_object"}}}))

    with_cohere(FakeLLM.json("{}")) do |provider, requests|
      expect_raises(ArgumentError, /response_format/) { protocol(provider).create_batch([given]) }
      requests.should be_empty
      SpecDatasets.uploads.should be_empty
    end
  end

  it "refuses a submission that mixes chat and embeddings, or models" do
    chat = request(%({"custom_id": "0", "model": "#{MODEL}", "payload": {"messages": []}}))
    embedding = request(%({"custom_id": "1", "model": "#{MODEL}", "payload": {"texts": ["Ruby"]}}))
    other = request(%({"custom_id": "1", "model": "command-r-08-2024", "payload": {"messages": []}}))

    expect_raises(ArgumentError, /cannot mix chat and embeddings/) { protocol.create_batch([chat, embedding]) }
    expect_raises(CrystalLLM::Error, /Cohere batch requests must use one model/) do
      protocol.create_batch([chat, other])
    end
  end

  it "leaves embedding dimensions to Cohere" do
    given = request(%({"custom_id": "0", "text": "Ruby", "payload": {"texts": ["Ruby"], "output_dimension": 256}}))

    protocol.render_batch_request(given, type: "batch-embed-v2-input")["body"]["output_dimension"].should eq(256)
  end

  it "rejects duplicate result IDs and retains cancellation status" do
    SpecDatasets.rows = [embedding_row("0", [[1, 2]], 2), embedding_row("0", [[3, 4]], 2)]
    running = FakeLLM.json(batch_data(EMBEDDING_MODEL, 2))
    cancelled = FakeLLM.json(batch_data(EMBEDDING_MODEL, 2, "BATCH_STATUS_CANCELED"))

    with_cohere(running, running, FakeLLM.json("{}"), cancelled) do |_provider, requests|
      batch = CrystalLLM::Batch.find("batch_ruby", provider: :cohere)
      expect_raises(CrystalLLM::Error, "Duplicate batch result index: 0") { batch.results }

      batch.cancel.cancelled?.should be_true
      requests[2].method.should eq("POST")
      requests[2].resource.should eq("/v2/batches/batch_ruby/cancel")
    end
  end

  it "does not fetch an output dataset while a batch reports an empty output ID" do
    response = FakeLLM.json(batch_data(MODEL, 1, "BATCH_STATUS_QUEUED", output_dataset_id: ""))

    with_cohere(response) do |provider, requests|
      protocol(provider).batch_results("batch_ruby").should be_empty
      requests.map(&.resource).should eq(["/v2/batches/batch_ruby"])
      provider.batch_status("BATCH_STATUS_QUEUED", completed: false).should eq("pending")
    end
  end

  it "does not repeat a batch submission after an uncertain server response" do
    given = request(%({"custom_id": "0", "model": "#{MODEL}",
      "payload": {"messages": [{"role": "user", "content": [{"type": "text", "text": "Reply with Ruby only."}]}]}}))
    unavailable = FakeLLM.json(%({"message": "Upstream unavailable"}), status: 502)

    with_cohere(unavailable, max_retries: 2) do |provider, requests|
      expect_raises(CrystalLLM::Error, /Upstream unavailable/) { provider.create_batch([given]) }
      requests.size.should eq(1)
      SpecDatasets.uploads.first[2].should eq("batch-chat-v2-input")
    end
  end

  it "reads the status Cohere reports" do
    protocol.parse_batch_status("BATCH_STATUS_COMPLETED", completed: true).should eq("succeeded")
    protocol.parse_batch_status("BATCH_STATUS_CANCELED", completed: true).should eq("cancelled")
    protocol.parse_batch_status("BATCH_STATUS_FAILED", completed: true).should eq("failed")
    protocol.parse_batch_status("BATCH_STATUS_IN_PROGRESS", completed: false).should eq("pending")
    CrystalLLM::Protocols::Cohere.batches?.should be_true
  end

  it "keeps the usage of a chat answer it could not read, under the model it asked for" do
    row = JSON.parse(%({"custom_id": "0", "body": {
      "usage": {"billed_units": {"input_tokens": 70, "output_tokens": 80}},
      "message": {"tool_calls": [{"id": "t", "type": "function", "function": {"name": "f", "arguments": "{\\"a\\":"}}]},
      "finish_reason": "MAX_TOKENS"}}))

    result = protocol.result_for(row, "m")

    result.failure_status.should eq("failed")
    result.result.should be_nil
    billed = result.billed.not_nil!
    billed.model.should eq("m")
    billed.tokens.input.should eq(70)
    billed.tokens.output.should eq(80)
  end
end
