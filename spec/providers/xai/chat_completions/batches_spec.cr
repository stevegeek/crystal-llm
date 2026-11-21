# ported from spec/ruby_llm/providers/xai/chat_completions/batches_spec.rb @ ruby_llm 2.2.3.

require "../../../spec_helper"
require "../../../support/xai_provider"

private def protocol : XAISpec::ChatCompletions
  XAISpec.chat_completions
end

private def j(text : String) : JSON::Any
  JSON.parse(text)
end

describe CrystalLLM::Providers::XAI::ChatCompletions::Batches do
  describe "#xai_batch_request" do
    it "preserves Responses input, tools, and schema when submitting a batch" do
      payload = %({"model": "grok-4.3", "input": [{"role": "user", "content": "Hi"}],
        "tools": [{"type": "web_search"}],
        "text": {"format": {"type": "json_schema", "schema": {"type": "object"}}}})

      formatted = protocol.batch_request(XAISpec.json(%({"custom_id": "0",
        "payload": #{payload.sub(%("tools"), %("stream": false, "tools"))}})))

      JSON::Any.new(formatted).should eq(j(%({"batch_request_id": "0", "batch_request": {"responses": #{payload}}})))
    end

    it "wraps chat completion payloads as chat_get_completion requests" do
      formatted = protocol.batch_request(XAISpec.json(%({"custom_id": "0", "payload": {"model": "grok-4.3",
        "messages": [{"role": "user", "content": "Hi"}], "stream": false}})))

      JSON::Any.new(formatted).should eq(j(%({"batch_request_id": "0", "batch_request": {"chat_get_completion": {
        "model": "grok-4.3", "messages": [{"role": "user", "content": "Hi"}]}}})))
    end

    it "keeps the model per request so mixed-model batches remain request-scoped" do
      requests = [XAISpec.json(%({"custom_id": "0", "payload": {"model": "grok-4.3", "messages": []}})),
                  XAISpec.json(%({"custom_id": "1", "payload": {"model": "grok-4.1", "messages": []}}))]

      formatted = requests.map { |request| JSON::Any.new(protocol.batch_request(request)) }

      formatted.map(&.dig("batch_request", "chat_get_completion", "model")).should eq(%w[grok-4.3 grok-4.1])
    end
  end

  describe "#parse_batch_response" do
    it "marks batches complete when no requests are pending" do
      attributes = protocol.batch_response(%({"batch_id": "batch_123",
        "state": {"num_requests": 2, "num_pending": 0, "num_success": 2, "num_error": 0}}))

      JSON::Any.new(attributes).should eq(j(%({"id": "batch_123", "raw_status": "completed", "completed": true,
        "request_count": 2,
        "request_counts": {"num_requests": 2, "num_pending": 0, "num_success": 2, "num_error": 0}})))
    end
  end

  describe "#parse_batch_result" do
    it "parses successful chat_get_completion results" do
      result = protocol.batch_result(%({"batch_request_id": "1", "batch_result": {"response": {"chat_get_completion": {
        "model": "grok-4.3", "choices": [{"message": {"role": "assistant", "content": "Hello"}}],
        "usage": {"prompt_tokens": 2, "completion_tokens": 1, "cost_in_usd_ticks": 3604800}}}}}))

      result.index.should eq(1)
      message = result.result.as(CrystalLLM::Message)
      message.content.should eq("Hello")
      message.model.should eq("grok-4.3")
      message.tokens.reported_cost.not_nil!.should be_close(0.00036048, 1e-12)
    end
  end

  describe "#parse_batch_response state shapes" do
    it "reads the xAI state block" do
      JSON::Any.new(protocol.batch_response(%({"batch_id": "batch_1",
        "state": {"num_requests": 2, "num_pending": 0}}))).should eq(j(%({"id": "batch_1",
        "raw_status": "completed", "completed": true, "request_count": 2,
        "request_counts": {"num_requests": 2, "num_pending": 0}})))
    end

    it "reports a state carrying an error as failed and still running" do
      attributes = protocol.batch_response(%({"id": "batch_1",
        "state": {"num_requests": 2, "num_pending": 1, "error": "boom"}}))

      {attributes["raw_status"], attributes["completed"]}.should eq({"failed", false})
    end

    it "reports a batch whose requests were cancelled as cancelled" do
      attributes = protocol.batch_response(%({"batch_id": "batch_1", "cancel_time": "2026-10-11T00:00:00Z",
        "cancel_by_xai_message": null, "state": {"num_requests": 3, "num_pending": 0, "num_success": 1,
        "num_error": 0, "num_cancelled": 2}}))

      {attributes["raw_status"], attributes["completed"]}.should eq({"cancelled", true})
      protocol.parse_batch_status(attributes["raw_status"].as_s, completed: true).should eq("cancelled")
    end

    it "keeps a batch being cancelled pending while requests are still running" do
      attributes = protocol.batch_response(%({"batch_id": "batch_1", "cancel_time": "2026-10-11T00:00:00Z",
        "state": {"num_requests": 3, "num_pending": 1, "num_cancelled": 2}}))

      {attributes["raw_status"], attributes["completed"]}.should eq({"processing", false})
    end

    it "reports a batch cancelled after every request finished as succeeded" do
      attributes = protocol.batch_response(%({"batch_id": "batch_1", "cancel_time": "2026-10-11T00:00:00Z",
        "state": {"num_requests": 2, "num_pending": 0, "num_success": 2, "num_cancelled": 0}}))

      protocol.parse_batch_status(attributes["raw_status"].as_s, completed: true).should eq("succeeded")
      protocol.parse_batch_status("failed", completed: true).should eq("failed")
      protocol.parse_batch_status("completed", completed: false).should eq("pending")
    end

    it "falls back to a plain status field" do
      attributes = protocol.batch_response(%({"id": "batch_1", "status": "queued"}))

      {attributes["raw_status"], attributes["completed"]}.should eq({"queued", false})
    end
  end

  describe "#parse_batch_result response shapes" do
    it "fails only the slot whose tool call was cut off and keeps its usage" do
      call = %({"id": "t", "type": "function", "function": {"name": "f", "arguments": "{\\"a\\":"}})
      body = %({"model": "m", "usage": {"prompt_tokens": 70, "completion_tokens": 80},
        "choices": [{"finish_reason": "length", "message": {"tool_calls": [#{call}]}}]})

      result = protocol.batch_result(%({"batch_request_id": "4", "response": {"chat_get_completion": #{body}}}))

      {result.index, result.result, result.failure_status}.should eq({4, nil, "failed"})
      tokens = result.billed.not_nil!.tokens
      tokens.input.should eq(70)
      tokens.output.should eq(80)
    end

    it "reads a result nested directly under response" do
      result = protocol.batch_result(%({"custom_id": "3", "response": {"chat_get_completion": {"model": "grok-4.3",
        "choices": [{"message": {"role": "assistant", "content": "Hi"}}]}}}))

      result.index.should eq(3)
      result.result.as(CrystalLLM::Message).content.should eq("Hi")
    end

    it "warns and returns no message for a failed row" do
      result = protocol.batch_result(%({"batch_request_id": "4", "error": "rate limited"}))

      result.index.should eq(4)
      result.result.should be_nil
      result.failure_status.should eq("failed")
    end
  end

  describe "the batch lifecycle" do
    it "finds, cancels, and pages through results" do
      first_page = %({"results": [{"batch_request_id": "0", "batch_result": {"response": {"chat_get_completion": {
        "model": "grok-4.3", "choices": [{"message": {"role": "assistant", "content": "A"}}]}}}}],
        "pagination_token": "next"})
      last_page = %({"batch_results": [{"batch_request_id": "1", "error": "boom"}]})

      XAISpec.with_server(FakeLLM.json(%({"batch_id": "b1", "state": {"num_requests": 2, "num_pending": 2}})),
        FakeLLM.json(%({"batch_id": "b1", "state": {"num_requests": 2, "num_pending": 0, "num_cancelled": 2}})),
        FakeLLM.json(first_page), FakeLLM.json(last_page)) do |provider, requests|
        dialect = XAISpec.chat_completions(XAISpec.model, provider)

        dialect.find_batch("b1")["raw_status"].should eq("processing")
        dialect.cancel_batch("b1")["raw_status"].should eq("cancelled")
        results = dialect.batch_results("b1")

        results.map(&.index).should eq([0, 1])
        results[0].result.as(CrystalLLM::Message).content.should eq("A")
        results[1].failure_status.should eq("failed")
        requests.map { |request| {request.method, request.resource} }.should eq([
          {"GET", "/v1/batches/b1"}, {"POST", "/v1/batches/b1:cancel"},
          {"GET", "/v1/batches/b1/results?limit=100"},
          {"GET", "/v1/batches/b1/results?limit=100&pagination_token=next"},
        ])
      end
    end
  end
end
