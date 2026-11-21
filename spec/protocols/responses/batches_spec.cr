# ported from spec/ruby_llm/protocols/responses/batches_spec.rb and
# spec/ruby_llm/protocols/openai/batches_spec.rb (the Responses examples) @ ruby_llm 2.2.3
#
# Where ruby_llm stubs the connection and the upload, a local server stands
# for the Files and Batches endpoints.
require "http/formdata"
require "../responses_helper"

private def j(text : String) : JSON::Any
  ResponsesSpec.json(text)
end

private def request(custom_id : String, model : String, payload : String) : CrystalLLM::Protocol::Payload
  j({custom_id: custom_id, model: model, payload: j(payload)}.to_json).as_h
end

# A server that stores what is uploaded and answers the batch endpoints.
# *files* maps a file id to its content.
private def with_batch_server(batch : String = %({"id": "batch_123", "status": "validating"}),
                              files : Hash(String, String) = {} of String => String, &)
  handler = ->(context : HTTP::Server::Context, _count : Int32) do
    resource = context.request.resource
    if resource == "/v1/files"
      context.response.content_type = "application/json"
      context.response.print(%({"id": "file_123", "filename": "crystal_llm_batch.jsonl", "purpose": "batch"}))
    elsif (match = resource.match(/\A\/v1\/files\/(.+)\/content\z/))
      context.response.content_type = "application/jsonl"
      context.response.print(files[match[1]])
    else
      context.response.content_type = "application/json"
      context.response.print(batch)
    end
  end
  TransportSpec.with_server(handler) do |base, requests|
    yield ResponsesSpec.openai("#{base}/v1"), requests
  end
end

# The file part of a multipart upload, and the fields sent with it.
private def uploaded(request : TransportSpec::Request) : {String, Hash(String, String), String?}
  boundary = request.headers["Content-Type"].split("boundary=", 2).last
  fields = {} of String => String
  content = ""
  filename = nil
  HTTP::FormData.parse(IO::Memory.new(request.body), boundary) do |part|
    if part.name == "file"
      content = part.body.gets_to_end
      filename = part.filename
    else
      fields[part.name] = part.body.gets_to_end
    end
  end
  {content, fields, filename}
end

private def result_line(custom_id : String, body : String, *, status : Int32 = 200) : String
  {custom_id: custom_id, response: {status_code: status, body: j(body)}}.to_json
end

private CUT_OFF = %({"id": "resp", "model": "m", "usage": {"input_tokens": 70, "output_tokens": 80},
  "status": "incomplete", "incomplete_details": {"reason": "max_output_tokens"},
  "output": [{"type": "function_call", "call_id": "c", "name": "f", "arguments": "{\\"a\\":"}]})

private GOOD = %({"id": "resp", "model": "m", "status": "completed", "usage": {"input_tokens": 3, "output_tokens": 1},
  "output": [{"type": "message", "content": [{"type": "output_text", "text": "fine"}]}]})

describe CrystalLLM::Protocols::Responses::Batches do
  it "is composed into OpenAI's Responses protocol" do
    protocol = CrystalLLM::Providers::OpenAI.protocols["responses"]

    protocol.should eq(CrystalLLM::Providers::OpenAI::ResponsesWithBatches)
    protocol.batches?.should be_true
    CrystalLLM::Providers::OpenAI::Responses.batches?.should be_false
  end

  describe "#create_batch" do
    it "uploads JSONL through the provider files API and creates a Responses batch" do
      with_batch_server do |provider, requests|
        batch = provider.create_batch([
          request("0", "gpt-5.6-luna", %({"model": "gpt-5.6-luna", "input": [{"role": "user", "content": "hi"}],
                                         "stream": false})),
          request("1", "gpt-5.6-luna", %({"model": "gpt-5.6-luna", "input": [{"role": "user", "content": "ho"}]})),
        ])

        requests.map(&.resource).should eq(["/v1/files", "/v1/batches"])
        content, fields, filename = uploaded(requests[0])
        fields.should eq({"purpose" => "batch"})
        filename.should eq("crystal_llm_batch.jsonl")
        lines = content.lines.map { |line| j(line) }
        lines.size.should eq(2)
        lines[0].should eq(j(%({"custom_id": "0", "method": "POST", "url": "/v1/responses",
                               "body": {"model": "gpt-5.6-luna", "input": [{"role": "user", "content": "hi"}]}})))
        lines[1]["custom_id"].should eq("1")
        j(requests[1].body).should eq(j(%({"input_file_id": "file_123", "endpoint": "/v1/responses",
                                           "completion_window": "24h"})))
        batch["id"].should eq("batch_123")
        batch["raw_status"].should eq("validating")
        batch["completed"].should eq(false)
      end
    end

    it "rejects mixed-model batches" do
      requests = [
        request("0", "gpt-5.6-luna", %({"model": "gpt-5.6-luna", "input": [{"role": "user", "content": "hi"}]})),
        request("1", "gpt-5.6-terra", %({"model": "gpt-5.6-terra", "input": [{"role": "user", "content": "hi"}]})),
      ]

      with_batch_server do |provider, sent|
        expect_raises(CrystalLLM::Error, /one model/) { provider.create_batch(requests) }
        sent.should be_empty
      end
    end

    it "rejects unsupported payload shapes" do
      protocol = CrystalLLM::Providers::OpenAI::ResponsesWithBatches.new(ResponsesSpec.openai)

      expect_raises(CrystalLLM::Error, "openai batch requests require responses payloads") do
        protocol.create_batch([request("0", "m", %({"messages": []}))])
      end
    end
  end

  describe "#find_batch and #cancel_batch" do
    it "reads the state of a batch" do
      batch = %({"id": "batch_123", "status": "completed", "endpoint": "/v1/responses",
                 "request_counts": {"total": 2, "completed": 1, "failed": 1}})
      with_batch_server(batch) do |provider, requests|
        found = provider.find_batch("batch_123")

        requests.first.method.should eq("GET")
        requests.first.resource.should eq("/v1/batches/batch_123")
        found["id"].should eq("batch_123")
        found["raw_status"].should eq("completed")
        found["completed"].should eq(true)
        found["request_counts"].should eq(j(%({"total": 2, "completed": 1, "failed": 1})))
        found["request_count"].should eq(2)
        found["endpoint"].should eq("/v1/responses")
      end
    end

    it "leaves out what the provider does not report" do
      with_batch_server(%({"id": "batch_123", "status": "in_progress"})) do |provider, _requests|
        provider.find_batch("batch_123").keys.should contain("completed")
        provider.find_batch("batch_123").has_key?("request_counts").should be_false
        provider.find_batch("batch_123").has_key?("request_count").should be_false
      end
    end

    it "cancels a batch" do
      with_batch_server(%({"id": "batch_123", "status": "cancelling"})) do |provider, requests|
        cancelled = provider.cancel_batch("batch_123")

        requests.first.method.should eq("POST")
        requests.first.resource.should eq("/v1/batches/batch_123/cancel")
        cancelled["raw_status"].should eq("cancelling")
        cancelled["completed"].should eq(false)
      end
    end
  end

  describe "#parse_batch_status" do
    it "reads the provider's statuses" do
      provider = ResponsesSpec.openai

      provider.batch_status("in_progress", completed: false).should eq("pending")
      provider.batch_status("completed", completed: true).should eq("succeeded")
      provider.batch_status("cancelled", completed: true).should eq("cancelled")
      provider.batch_status("failed", completed: true).should eq("failed")
      provider.batch_status("expired", completed: true).should eq("failed")
    end
  end

  describe "#batch_results" do
    it "reads the output and the error file, in whatever order the lines arrive" do
      batch = %({"id": "batch_123", "status": "completed", "endpoint": "/v1/responses",
                 "output_file_id": "file_out", "error_file_id": "file_err"})
      files = {
        "file_out" => [result_line("1", GOOD), result_line("0", GOOD)].join("\n") + "\n",
        "file_err" => {custom_id: "2", response: {status_code: 400, body: {error: {message: "Bad input"}}}}.to_json,
      }
      with_batch_server(batch, files) do |provider, requests|
        results = provider.batch_results("batch_123", batch_protocol: "responses")

        requests.map(&.resource).should eq(["/v1/batches/batch_123", "/v1/files/file_out/content",
                                            "/v1/files/file_err/content"])
        results.map(&.index).should eq([1, 0, 2])
        results[0].result.as(CrystalLLM::Message).content.should eq("fine")
        results[0].result.as(CrystalLLM::Message).raw.should be_a(Hash(String, JSON::Any))
        results[0].failure_status.should be_nil
        results[2].result.should be_nil
        results[2].failure_status.should eq("failed")
      end
    end

    it "reads nothing from a batch that wrote no file" do
      with_batch_server(%({"id": "batch_123", "status": "completed", "output_file_id": ""})) do |provider, _requests|
        provider.batch_results("batch_123", batch_protocol: "responses").should be_empty
      end
    end

    it "fails only the Responses slot whose tool call was cut off" do
      batch = %({"id": "batch_123", "status": "completed", "output_file_id": "file_out"})
      body = j(CUT_OFF).as_h.reject("usage", "model").to_json
      files = {"file_out" => [result_line("1", body), result_line("0", GOOD)].join("\n")}
      with_batch_server(batch, files) do |provider, _requests|
        results = provider.batch_results("batch_123", batch_protocol: "responses")

        results.map(&.index).should eq([1, 0])
        results[0].result.should be_nil
        results[0].failure_status.should eq("failed")
        results[0].billed.should be_nil
        results[1].result.as(CrystalLLM::Message).content.should eq("fine")
      end
    end

    it "keeps the usage of a Responses slot it could not read" do
      batch = %({"id": "batch_123", "status": "completed", "output_file_id": "file_out"})
      with_batch_server(batch, {"file_out" => result_line("1", CUT_OFF)}) do |provider, _requests|
        result = provider.batch_results("batch_123", batch_protocol: "responses").first
        billed = result.billed.not_nil!

        result.failure_status.should eq("failed")
        billed.model.should eq("m")
        billed.tokens.input.should eq(70)
        billed.tokens.output.should eq(80)
      end
    end

    it "reports a request the provider cancelled as cancelled" do
      batch = %({"id": "batch_123", "status": "cancelled", "error_file_id": "file_err"})
      line = {custom_id: "0", response: nil, error: {code: "batch_cancelled", message: "Batch was cancelled"}}
      with_batch_server(batch, {"file_err" => line.to_json}) do |provider, _requests|
        result = provider.batch_results("batch_123", batch_protocol: "responses").first

        result.index.should eq(0)
        result.failure_status.should eq("failed")
      end
    end
  end
end
