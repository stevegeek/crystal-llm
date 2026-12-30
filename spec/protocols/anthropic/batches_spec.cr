# ported from spec/ruby_llm/protocols/anthropic/batches_spec.rb @ ruby_llm 2.3.0
#
# Where ruby_llm stubs HTTP, the requests here go to a server on 127.0.0.1.
require "../anthropic_helper"

private def j(text : String) : JSON::Any
  AnthropicSpec.j(text)
end

private def protocol
  AnthropicSpec.batch_protocol
end

private def requests_of(text : String) : Array(AnthropicSpec::Payload)
  j(text).as_a.map(&.as_h)
end

private IN_PROGRESS  = FakeLLM.json(%({"id": "b", "processing_status": "in_progress"}))
private FILE_PAYLOAD = %({"messages": [{"role": "user", "content": [
  {"type": "document", "source": {"type": "file", "file_id": "f"}}]}]})

# The anthropic-beta header a batch of *requests* is submitted with.
private def submitted_betas(requests : String) : String?
  betas = nil
  AnthropicSpec.with_server(IN_PROGRESS) do |provider, received|
    AnthropicSpec.batch_protocol(provider).create_batch(requests_of(requests))
    betas = received.first.headers["anthropic-beta"]?
  end
  betas
end

private def ended_status(counts : String) : String
  protocol.batch_response(j(%({"id": "msgbatch_123", "processing_status": "ended",
                               "request_counts": #{counts}})))["raw_status"].as_s
end

describe CrystalLLM::Protocols::Anthropic::Batches do
  it "is composed into the protocol the Anthropic provider registers" do
    CrystalLLM::Providers::Anthropic.protocols["anthropic"].batches?.should be_true
    CrystalLLM::Protocols::Anthropic.batches?.should be_false
    AnthropicSpec.provider.batches?.should be_true
  end

  describe "#parse_batch_response" do
    it "normalizes the batch attributes" do
      attributes = protocol.batch_response(j(%({"id": "msgbatch_123", "processing_status": "in_progress",
        "request_counts": {"processing": 2, "succeeded": 0}})))

      JSON::Any.new(attributes).should eq(j(%({"id": "msgbatch_123", "raw_status": "in_progress",
        "completed": false, "request_counts": {"processing": 2, "succeeded": 0}, "request_count": 2})))
    end

    it "marks ended batches completed" do
      attributes = protocol.batch_response(j(%({"id": "msgbatch_123", "processing_status": "ended"})))

      attributes["completed"].should eq(true)
      attributes["raw_status"].should eq("ended")
    end

    it "names how an ended batch finished from its request counts" do
      counts = j(%({"processing": 0, "succeeded": 0, "errored": 1, "canceled": 0, "expired": 0})).as_h
      statuses = [counts, counts.merge({"canceled" => JSON::Any.new(2_i64)}),
                  counts.merge({"expired" => JSON::Any.new(2_i64)})].map { |given| ended_status(given.to_json) }

      statuses.should eq(%w[ended canceled expired])
    end

    it "keeps a batch that ended with successes succeeded when some requests were cancelled" do
      raw_status = ended_status(%({"processing": 0, "succeeded": 3, "errored": 0, "canceled": 1, "expired": 1}))

      protocol.parse_batch_status(raw_status, completed: true).should eq("succeeded")
    end
  end

  describe "#create_batch" do
    it "submits each request under its custom_id with its payload as params" do
      AnthropicSpec.with_server(FakeLLM.json(%({"id": "msgbatch_1", "processing_status": "in_progress"}))) do |provider, requests|
        batch = provider.create_batch(requests_of(%([{"custom_id": "0", "payload": {"model": "claude-haiku-4-5"}}])))

        requests.first.method.should eq("POST")
        requests.first.resource.should eq("/v1/messages/batches")
        JSON.parse(requests.first.body).should eq(
          j(%({"requests": [{"custom_id": "0", "params": {"model": "claude-haiku-4-5"}}]})))
        batch["id"].should eq("msgbatch_1")
        batch["raw_status"].should eq("in_progress")
        batch["batch_protocol"].should eq("anthropic")
      end
    end
  end

  describe "finding, cancelling, and reading a batch" do
    it "fetches and cancels a batch by id" do
      reply = FakeLLM.json(%({"id": "msgbatch_1", "processing_status": "canceling"}))
      AnthropicSpec.with_server(reply) do |provider, requests|
        provider.find_batch("msgbatch_1")["raw_status"].should eq("canceling")
        provider.cancel_batch("msgbatch_1")["completed"].should eq(false)

        requests.map { |request| {request.method, request.resource} }.should eq([
          {"GET", "/v1/messages/batches/msgbatch_1"}, {"POST", "/v1/messages/batches/msgbatch_1/cancel"},
        ])
        requests.last.body.should eq("{}")
      end
    end

    it "reads the results in whatever order the JSONL lists them" do
      lines = [
        %({"custom_id": "1", "result": {"type": "errored", "error": {"type": "error",
           "error": {"type": "invalid_request_error", "message": "too long"}}}}),
        %({"custom_id": "0", "result": {"type": "succeeded", "message": {"model": "claude-haiku-4-5",
           "content": [{"type": "text", "text": "Jupiter"}], "usage": {"input_tokens": 10, "output_tokens": 2}}}}),
      ].map { |line| j(line).to_json }
      reply = FakeLLM::Reply.new(body: lines.join("\n") + "\n", content_type: "application/x-jsonl")

      AnthropicSpec.with_server(reply) do |provider, requests|
        results = provider.batch_results("msgbatch_1")

        requests.first.resource.should eq("/v1/messages/batches/msgbatch_1/results")
        results.map(&.index).should eq([1, 0])
        results.first.failure_status.should eq("failed")
        results.last.result.as(CrystalLLM::Message).content.should eq("Jupiter")
      end
    end

    it "reads a single result the server labelled as JSON" do
      line = %({"custom_id": "0", "result": {"type": "canceled"}})

      AnthropicSpec.with_server(FakeLLM.json(line)) do |provider, _requests|
        provider.batch_results("msgbatch_1").map(&.failure_status).should eq(%w[cancelled])
      end
    end
  end

  describe "#parse_batch_status" do
    it "succeeds only an ended batch that completed" do
      statuses = [{"ended", true}, {"ended", false}, {"canceling", true}].map do |(raw_status, completed)|
        protocol.parse_batch_status(raw_status, completed: completed)
      end

      statuses.should eq(%w[succeeded pending pending])
      AnthropicSpec.provider.batch_status("ended", completed: true).should eq("succeeded")
    end

    it "tells a cancelled or expired batch from one that succeeded" do
      %w[canceled expired].map { |raw_status| protocol.parse_batch_status(raw_status, completed: true) }.should eq(
        %w[cancelled failed])
    end
  end

  describe "#parse_batch_result" do
    it "parses succeeded results into messages keyed by submission index" do
      result = protocol.batch_result(j(%({"custom_id": "1", "result": {"type": "succeeded", "message": {
        "content": [{"type": "text", "text": "Jupiter"}], "model": "claude-haiku-4-5",
        "usage": {"input_tokens": 10, "output_tokens": 2}}}})))

      result.index.should eq(1)
      message = result.result.as(CrystalLLM::Message)
      message.content.should eq("Jupiter")
      message.model.should eq("claude-haiku-4-5")
      message.tokens.input.should eq(10)
      result.failure_status.should be_nil
    end

    it "logs and skips failed results" do
      result = nil
      log = capture_log do
        result = protocol.batch_result(j(%({"custom_id": "0", "result": {"type": "errored", "error": {
          "type": "error", "error": {"type": "invalid_request_error", "message": "too long"}}}})))
      end

      result.not_nil!.index.should eq(0)
      result.not_nil!.result.should be_nil
      result.not_nil!.failure_status.should eq("failed")
      log.should match(/errored: too long/)
    end

    it "normalizes canceled request results" do
      protocol.batch_result(j(%({"custom_id": "0", "result": {"type": "canceled"}}))).failure_status.should eq(
        "cancelled")
    end
  end

  describe "beta headers" do
    it "sends every beta any batch entry needs" do
      submitted_betas(%([{"custom_id": "0", "payload": #{FILE_PAYLOAD}},
        {"custom_id": "1", "payload": {"messages": [], "context_management": {"edits": []}}}])).should eq(
        "files-api-2025-04-14,compact-2026-01-12")
    end

    it "sends the MCP beta when an entry connects a server" do
      submitted_betas(%([{"custom_id": "0", "payload": {"messages": [], "mcp_servers": [{"name": "docs"}]}}])).should eq(
        "mcp-client-2026-11-21")
    end

    it "sends the MCP and compaction betas of one entry" do
      submitted_betas(%([{"custom_id": "0", "payload": {"messages": [], "mcp_servers": [{"name": "docs"}],
        "context_management": {"edits": []}}}])).to_s.split(',').sort.should eq(
        %w[compact-2026-01-12 mcp-client-2026-11-21])
    end

    it "sends the binding beta an entry's thinking needs" do
      submitted_betas(%([{"custom_id": "0", "payload": {"messages": [],
        "thinking": {"type": "adaptive", "block_binding": {"prefix_mismatch_behavior": "drop_block"}}}}])).should eq(
        "thinking-binding-controls-2026-08-01")
    end

    it "sends the betas each chat set with with_headers, whatever their spelling" do
      submitted_betas(%([
        {"custom_id": "0", "payload": {"messages": []}, "headers": {"anthropic-beta": "one,two"}},
        {"custom_id": "1", "payload": {"messages": []}, "headers": {"Anthropic-Beta": "two,three"}},
        {"custom_id": "2", "payload": {"messages": []}, "headers": {"x-other": "1"}}])).should eq("one,two,three")
    end

    it "carries a chat beta from with_headers into the batch request" do
      AnthropicSpec.with_server(IN_PROGRESS) do |provider, received|
        CrystalLLM::Provider.register(:anthropic, CrystalLLM::Providers::Anthropic)
        CrystalLLM.config.anthropic_api_key = "test-key"
        CrystalLLM.config.anthropic_api_base = provider.api_base
        chat = CrystalLLM.chat(model: "claude-haiku-4-5", provider: :anthropic)
          .with_headers({"Anthropic-Beta" => "mine"}).ask_later("Hi")

        CrystalLLM.batch(chat)

        received.map(&.resource).should eq(["/v1/messages/batches"])
        received.first.headers["anthropic-beta"]?.should eq("mine")
      end
    end

    it "sends no beta a plain batch does not need" do
      submitted_betas(%([{"custom_id": "0", "payload": {"messages": []}}])).should be_nil
    end

    it "sends the Files beta when counting tokens over an uploaded file" do
      AnthropicSpec.with_server(FakeLLM.json(%({"input_tokens": 5}))) do |provider, requests|
        AnthropicSpec.protocol(provider).count_tokens_request(j(FILE_PAYLOAD).as_h)

        requests.first.resource.should eq("/v1/messages/count_tokens")
        requests.first.headers["anthropic-beta"].should eq("files-api-2025-04-14")
      end
    end

    it "joins a beta from with_headers whatever its capitalization" do
      protocol.tool_headers({"anthropic-beta" => "mcp"}, {"Anthropic-Beta" => "mine"}).should eq(
        {"anthropic-beta" => "mcp,mine"})
    end

    it "keeps a capitalized with_headers beta when compaction adds its own" do
      headers = protocol.apply_compaction_headers({"Anthropic-Beta" => "mine", "x-mine" => "1"},
        AnthropicSpec::Payload.new)

      headers.should eq({"anthropic-beta" => "mine,compact-2026-01-12", "x-mine" => "1"})
    end

    it "keeps a capitalized with_headers beta when a file adds its own" do
      protocol.betas({"Anthropic-Beta" => "mine"}, j(FILE_PAYLOAD).as_h).should eq(
        {"anthropic-beta" => "mine,files-api-2025-04-14"})
    end

    it "folds every spelling of the beta header into one" do
      protocol.betas({"Anthropic-Beta" => "a,b", "anthropic-BETA" => "b,c"}, AnthropicSpec::Payload.new).should eq(
        {"anthropic-beta" => "a,b,c"})
    end

    it "leaves headers without a beta alone" do
      protocol.betas({"x-mine" => "1"}, AnthropicSpec::Payload.new).should eq({"x-mine" => "1"})
    end

    it "finds a file in a block nested in a tool result" do
      payload = j(%({"messages": [{"content": [{"type": "tool_result",
        "content": [{"source": {"type": "file", "file_id": "f"}}]}]}]})).as_h

      protocol.provider_file_source?(payload).should be_true
    end

    it "joins a beta from with_headers with the one a server tool needs" do
      merged = protocol.tool_headers({"anthropic-beta" => "mcp", "x-tool" => "1"},
        {"anthropic-beta" => "mine", "x-mine" => "2"})

      merged.should eq({"anthropic-beta" => "mcp,mine", "x-tool" => "1", "x-mine" => "2"})
    end

    it "keeps tool headers when with_headers set no beta" do
      protocol.tool_headers({"anthropic-beta" => "mcp"}, AnthropicSpec::Headers.new).should eq(
        {"anthropic-beta" => "mcp"})
    end
  end
end
