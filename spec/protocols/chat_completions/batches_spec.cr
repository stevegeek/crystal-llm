# ported from spec/ruby_llm/protocols/chat_completions/batches_spec.rb @ ruby_llm 2.3.0.

require "../../spec_helper"
require "../../support/openai_provider"

private UPLOADED = FakeLLM.json({id: "file_123", filename: "crystal_llm_batch.jsonl", bytes: 10, purpose: "batch"})
private CREATED  = FakeLLM.json({id: "batch_123", status: "validating"})

private def protocol(provider : CrystalLLM::Provider) : CrystalLLM::Protocol
  CrystalLLM::Providers::OpenAI.protocols["chat_completions"].new(provider)
end

private def request(payload : String, model : String = "gpt-4o-mini-search-preview",
                    custom_id : String = "0") : CrystalLLM::Protocol::Payload
  JSON.parse(%({"custom_id": #{custom_id.to_json}, "model": #{model.to_json}, "payload": #{payload}})).as_h
end

# The JSONL line an upload carried.
private def uploaded_line(upload : TransportSpec::Request) : JSON::Any
  JSON.parse(upload.body.lines.find!(&.starts_with?("{")))
end

describe CrystalLLM::Protocols::ChatCompletions::Batches do
  it "is composed into the provider's chat_completions protocol" do
    CrystalLLM::Providers::OpenAI.protocols["chat_completions"].batches?.should be_true
    CrystalLLM::Protocols::ChatCompletions.batches?.should be_false
  end

  describe "#create_batch" do
    it "uploads JSONL through the provider files API and creates a Chat Completions batch" do
      OpenAISpec.with_server(UPLOADED, CREATED) do |provider, requests|
        batch = protocol(provider).create_batch([request(
          %({"model": "gpt-4o-mini-search-preview", "messages": [{"role": "user", "content": "Hi"}],
             "stream": false}))])

        batch["id"].should eq("batch_123")
        batch["raw_status"].should eq("validating")
        batch["completed"].should eq(false)

        upload = requests[0]
        upload.resource.should eq("/v1/files")
        upload.body.should contain(%(filename="crystal_llm_batch.jsonl"))
        upload.body.should contain("batch")
        line = uploaded_line(upload)
        line["custom_id"].should eq("0")
        line["method"].should eq("POST")
        line["url"].should eq("/v1/chat/completions")
        line["body"]["messages"].should eq(JSON.parse(%([{"role": "user", "content": "Hi"}])))
        line["body"].as_h.has_key?("stream").should be_false

        requests[1].resource.should eq("/v1/batches")
        JSON.parse(requests[1].body).should eq(JSON.parse(
          %({"input_file_id": "file_123", "endpoint": "/v1/chat/completions", "completion_window": "24h"})))
      end
    end

    it "rejects unsupported payload shapes" do
      OpenAISpec.with_server(UPLOADED, CREATED) do |provider, requests|
        expect_raises(CrystalLLM::Error, /chat completion payloads/) do
          protocol(provider).create_batch([request(%({"input": "hi"}))])
        end
        requests.should be_empty
      end
    end

    it "rejects mixed-model batches" do
      OpenAISpec.with_server(UPLOADED, CREATED) do |provider, _requests|
        expect_raises(CrystalLLM::Error, /one model/) do
          protocol(provider).create_batch([
            request(%({"messages": []}), model: "gpt-5.6-luna"),
            request(%({"messages": []}), model: "gpt-4o", custom_id: "1"),
          ])
        end
      end
    end
  end

  describe "#find_batch" do
    it "normalizes OpenAI batch attributes" do
      reply = FakeLLM.json({id: "batch_123", status: "completed", request_counts: {total: 2}})

      OpenAISpec.with_server(reply) do |provider, requests|
        protocol(provider).find_batch("batch_123").should eq(JSON.parse(%({"id": "batch_123",
          "raw_status": "completed", "completed": true, "request_counts": {"total": 2}, "request_count": 2})).as_h)
        requests.first.resource.should eq("/v1/batches/batch_123")
      end
    end
  end

  describe "#batch_results" do
    it "parses chat completion rows with the chat completions parser" do
      body = {model: "gpt-5.6-luna", choices: [{message: {role: "assistant", content: "Hello"}}],
              usage: {prompt_tokens: 2, completion_tokens: 1}}
      lines = [
        {custom_id: "1", response: {status_code: 200, body: body}}.to_json,
        {custom_id: "0", response: {status_code: 400, body: {error: {message: "Bad request"}}}}.to_json,
      ].join("\n")
      replies = [
        FakeLLM.json({id: "batch_123", status: "completed", output_file_id: "file_out"}),
        FakeLLM::Reply.new(body: lines, content_type: "application/jsonl"),
      ]

      OpenAISpec.with_server(replies) do |provider, requests|
        results = protocol(provider).batch_results("batch_123")

        requests.map(&.resource).should eq(%w[/v1/batches/batch_123 /v1/files/file_out/content])
        results.map(&.index).should eq([1, 0])
        message = results[0].result.as(CrystalLLM::Message)
        message.content.should eq("Hello")
        message.model.should eq("gpt-5.6-luna")
        message.tokens.input.should eq(2)
        message.raw.should eq(JSON.parse(body.to_json).as_h)
        results[1].result.should be_nil
        results[1].failure_status.should eq("failed")
      end
    end

    # From spec/ruby_llm/protocols/openai/batches_spec.rb.
    it "fails only the slots it cannot read, and keeps the usage they report" do
      call = {id: "t", type: "function", function: {name: "f", arguments: %({"a":)}}
      cut_off = [{finish_reason: "length", message: {tool_calls: [call]}}]
      lines = [
        {id: "c", choices: cut_off},
        {id: "c", model: "m", usage: {prompt_tokens: 70, completion_tokens: 80}, choices: cut_off},
        {id: "c", choices: [] of String},
        {id: "c", choices: [{finish_reason: "stop", message: {content: "fine"}}]},
      ].map_with_index { |body, index| {custom_id: index.to_s, response: {status_code: 200, body: body}}.to_json }
      replies = [
        FakeLLM.json({id: "batch_123", status: "completed", output_file_id: "file_out"}),
        FakeLLM::Reply.new(body: lines.join("\n"), content_type: "application/jsonl"),
      ]

      OpenAISpec.with_server(replies) do |provider, _requests|
        results = protocol(provider).batch_results("batch_123")

        results.map(&.index).should eq([0, 1, 2, 3])
        results.map(&.failure_status).should eq(["failed", "failed", "failed", nil])
        results.first(3).map(&.result).should eq([nil, nil, nil])
        results[0].billed.should be_nil
        billed = results[1].billed.not_nil!
        billed.model.should eq("m")
        billed.tokens.input.should eq(70)
        billed.tokens.output.should eq(80)
        results[3].result.as(CrystalLLM::Message).content.should eq("fine")
      end
    end
  end
end
