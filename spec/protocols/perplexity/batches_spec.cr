# ported from spec/ruby_llm/protocols/perplexity/batches_spec.rb @ ruby_llm 2.2.3
#
# Where ruby_llm stubs the connection and the upload, a local server stands
# for the Files and Batches endpoints.
require "http/formdata"
require "../../providers/perplexity_helper"

private def j(text : String) : JSON::Any
  PerplexitySpec.json(text)
end

private def protocol(provider : CrystalLLM::Provider = PerplexitySpec.provider) : CrystalLLM::Protocol
  provider.protocols["agent_responses"].new(provider)
end

private def batch_request(custom_id : String, model : String, payload) : CrystalLLM::Protocol::Payload
  j({custom_id: custom_id, model: model, payload: payload}.to_json).as_h
end

private def completed_body(text : String, status : String = "completed")
  {id: "resp_1", object: "response", status: status, model: "openai/gpt-5-nano",
   output: [{type: "message", role: "assistant", content: [{type: "output_text", text: text}]}],
   usage: {input_tokens: 3, output_tokens: 1, total_tokens: 4}}
end

# A server that stores what is uploaded and answers the batch endpoints.
# *files* maps a file id to its content.
private def with_batch_server(batch : String, files : Hash(String, String) = {} of String => String, &)
  handler = ->(context : HTTP::Server::Context, _count : Int32) do
    resource = context.request.resource
    if resource == "/v1/files"
      context.response.content_type = "application/json"
      context.response.print(%({"id": "file_1", "filename": "crystal_llm_batch.jsonl", "purpose": "batch"}))
    elsif (match = resource.match(/\A\/v1\/files\/(.+)\/content\z/))
      context.response.content_type = "application/jsonl"
      context.response.print(files[match[1]])
    else
      context.response.content_type = "application/json"
      context.response.print(batch)
    end
  end
  TransportSpec.with_server(handler) do |base, requests|
    yield PerplexitySpec.provider(base), requests
  end
end

# The file part of a multipart upload, and the fields sent with it.
private def uploaded(request : TransportSpec::Request) : {String, Hash(String, String)}
  boundary = request.headers["Content-Type"].split("boundary=", 2).last
  fields = {} of String => String
  content = ""
  HTTP::FormData.parse(IO::Memory.new(request.body), boundary) do |part|
    if part.name == "file"
      content = part.body.gets_to_end
    else
      fields[part.name] = part.body.gets_to_end
    end
  end
  {content, fields}
end

describe CrystalLLM::Protocols::Perplexity::Batches do
  it "makes the Agent API the batch protocol" do
    provider = PerplexitySpec.provider

    provider.batches?.should be_true
    (provider.protocols["agent_responses"] < CrystalLLM::Protocols::Perplexity::Agent).should be_true
    protocol(provider).is_a?(CrystalLLM::Protocols::Perplexity::Batches).should be_true
  end

  it "uploads Agent API requests as JSONL and creates the batch against /v1/responses" do
    batch = %({"id": "batch_1", "status": "validating", "request_counts": {"total": 1}})
    with_batch_server(batch) do |provider, requests|
      description = provider.create_batch([batch_request("0", "openai/gpt-5-nano",
        {model: "openai/gpt-5-nano", input: "Hi", stream: true})])

      requests.map(&.resource).should eq(%w[/v1/files /v1/batches])
      content, fields = uploaded(requests[0])
      j(content).should eq(j(%({"custom_id": "0", "method": "POST", "url": "/v1/responses",
                                "body": {"model": "openai/gpt-5-nano", "input": "Hi"}})))
      fields["purpose"].should eq("batch")
      CompatSpec.body(requests[1]).should eq(
        j(%({"input_file_id": "file_1", "endpoint": "/v1/responses", "completion_window": "24h"})))
      requests[1].headers["Idempotency-Key"].should match(/\A[0-9a-f]{8}-/)
      description["id"].should eq("batch_1")
      description["raw_status"].should eq("validating")
      description["completed"].should eq(false)
      description["request_count"].should eq(1)
    end
  end

  it "refuses mixed models and payloads that are not Agent API requests before uploading" do
    with_batch_server(%({})) do |provider, requests|
      mixed = [batch_request("0", "a", {input: "Hi"}), batch_request("1", "b", {input: "Hi"})]
      chat_payload = [batch_request("0", "a", {messages: [] of String})]

      expect_raises(CrystalLLM::Error, /one model per submission/) { protocol(provider).create_batch(mixed) }
      expect_raises(CrystalLLM::Error, /require responses payloads/) { protocol(provider).create_batch(chat_payload) }
      requests.should be_empty
    end
  end

  it "reads a batch under /v1/batches" do
    with_batch_server(%({"id": "batch_1", "status": "expired"})) do |provider, requests|
      found = protocol(provider).find_batch("batch_1")

      {requests.first.method, requests.first.resource}.should eq({"GET", "/v1/batches/batch_1"})
      found["completed"].should eq(true)
      found["raw_status"].should eq("expired")
    end
  end

  it "cancels a batch under /v1/batches" do
    with_batch_server(%({"id": "batch_1", "status": "cancelling"})) do |provider, requests|
      cancelled = protocol(provider).cancel_batch("batch_1")

      {requests.first.method, requests.first.resource}.should eq({"POST", "/v1/batches/batch_1/cancel"})
      cancelled["completed"].should eq(false)
      cancelled["raw_status"].should eq("cancelling")
    end
  end

  it "collects answers, failed responses, rejected requests, and expired requests from both files" do
    output = [{custom_id: "1", response: {status_code: 200, body: completed_body("Jupiter")}, error: nil},
              {custom_id: "2", response: {status_code: 200, body: completed_body("x", "failed")}, error: nil}]
    errors = [{custom_id: "0", response: {status_code: 400, body: {error: {message: "too long"}}}, error: nil},
              {custom_id: "3", response: nil, error: {code: "batch_expired", message: "Expired before it ran."}}]
    batch = %({"id": "batch_1", "status": "completed", "output_file_id": "file_out", "error_file_id": "file_err"})
    files = {"file_out" => output.map(&.to_json).join("\n"), "file_err" => errors.map(&.to_json).join("\n")}
    with_batch_server(batch, files) do |provider, requests|
      results = protocol(provider).batch_results("batch_1").sort_by(&.index)

      requests.map(&.resource).should eq(%w[/v1/batches/batch_1 /v1/files/file_out/content
        /v1/files/file_err/content])
      results.map(&.index).should eq([0, 1, 2, 3])
      results[1].result.as(CrystalLLM::Message).content.should eq("Jupiter")
      [results[0], results[2], results[3]].map { |slot| {slot.result, slot.failure_status} }
        .should eq([{nil, "failed"}, {nil, "failed"}, {nil, "failed"}])
    end
  end

  it "retries the create after a 429, under the same Idempotency-Key" do
    handler = ->(context : HTTP::Server::Context, count : Int32) do
      context.response.content_type = "application/json"
      if context.request.resource == "/v1/files"
        context.response.print(%({"id": "file_1", "purpose": "batch"}))
      elsif count == 2
        context.response.status_code = 429
        context.response.print(%({"error": {"message": "Too many requests"}}))
      else
        context.response.print(%({"id": "batch_1", "status": "validating"}))
      end
    end
    TransportSpec.with_server(handler) do |base, requests|
      PerplexitySpec.provider(base).create_batch([batch_request("0", "m", {model: "m", input: "Hi"})])

      requests.map(&.resource).should eq(%w[/v1/files /v1/batches /v1/batches])
      requests[1].headers["Idempotency-Key"].should eq(requests[2].headers["Idempotency-Key"])
    end
  end
end
