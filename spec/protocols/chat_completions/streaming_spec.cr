# ported from spec/ruby_llm/protocols/chat_completions/streaming_spec.rb @ ruby_llm 2.3.0.

require "../../spec_helper"
require "../../support/openai_provider"

# Reads the private stream error mapping.
private class StreamingSpecProtocol < CrystalLLM::Protocols::ChatCompletions
  def streaming_error(data : String) : {Int32?, String?}?
    parse_streaming_error(data)
  end
end

private def protocol : StreamingSpecProtocol
  StreamingSpecProtocol.new(OpenAISpec.provider, OpenAISpec.model)
end

private def build_chunk(json : String) : CrystalLLM::Chunk
  protocol.build_chunk(JSON.parse(json).as_h)
end

private def streaming_error(error) : {Int32?, String?}
  protocol.streaming_error(error.to_json).not_nil!
end

# Streams *replies* through the provider's chat_completions protocol and
# returns the message and the chunks.
private def stream(*replies : FakeLLM::Reply, tools = OpenAISpec.tools) : {CrystalLLM::Message, Array(CrystalLLM::Chunk)}
  chunks = [] of CrystalLLM::Chunk
  message = nil
  OpenAISpec.with_server(*replies) do |provider, _requests|
    message = provider.complete([OpenAISpec.user("Hi")], tools: tools, temperature: nil, model: OpenAISpec.model,
      protocol: "chat_completions") { |chunk| chunks << chunk }
  end
  {message.not_nil!, chunks}
end

describe CrystalLLM::Protocols::ChatCompletions::Streaming do
  it "splits thinking chunk deltas from content deltas" do
    thinking_chunk = build_chunk(%({"model": "mistral-small-latest", "choices": [{"delta": {"content": [
      {"type": "thinking", "thinking": [{"type": "text", "text": "pondering"}], "closed": true},
      {"type": "text", "text": "Four"}]}}]}))

    thinking_chunk.thinking.not_nil!.text.should eq("pondering")
    thinking_chunk.content.should eq("Four")
    thinking_chunk.model.should eq("mistral-small-latest")
    thinking_chunk.role.should eq("assistant")

    text_chunk = build_chunk(%({"model": "mistral-small-latest", "choices": [{"delta": {"content": " and more"}}]}))

    text_chunk.thinking.should be_nil
    text_chunk.content.should eq(" and more")
  end

  it "reads reasoning deltas and their signature" do
    chunk = build_chunk(%({"choices": [{"delta": {"reasoning_content": "why", "reasoning_signature": "sig"}}]}))
    other = build_chunk(%({"choices": [{"delta": {"reasoning": "because"}}]}))

    chunk.thinking.not_nil!.text.should eq("why")
    chunk.thinking.not_nil!.signature.should eq("sig")
    other.thinking.not_nil!.text.should eq("because")
  end

  it "leaves tokens unknown on chunks that report no usage" do
    chunk = build_chunk(%({"model": "mistral-small-latest", "choices": [{"delta": {"content": "Four"}}]}))

    chunk.tokens.to_h.should be_empty
  end

  it "reads the usage of the last chunk" do
    chunk = build_chunk(%({"choices": [], "usage": {"prompt_tokens": 10, "completion_tokens": 4,
      "prompt_tokens_details": {"cached_tokens": 6}, "completion_tokens_details": {"reasoning_tokens": 3}}}))

    chunk.tokens.input.should eq(4)
    chunk.tokens.output.should eq(4)
    chunk.tokens.cache_read.should eq(6)
    chunk.tokens.thinking.should eq(3)
  end

  it "streams refusal deltas as content" do
    chunk = build_chunk(%({"model": "gpt-4o", "choices": [{"delta": {"content": null, "refusal": "I cannot help"}}]}))

    chunk.content.should eq("I cannot help")
  end

  it "reads the content of a whole message sent as one event" do
    chunk = build_chunk(%({"choices": [{"message": {"content": "All at once"}}]}))

    chunk.content.should eq("All at once")
  end

  it "preserves raw finish reasons on chunks" do
    chunk = build_chunk(%({"model": "gpt-5.4-nano", "choices": [{"delta": {"content": ""},
      "finish_reason": "tool_calls"}]}))

    chunk.finish_reason.should eq("tool_calls")
  end

  it "keys streamed tool calls by index and keeps their argument text" do
    chunk = build_chunk(%({"choices": [{"delta": {"tool_calls": [
      {"index": 0, "id": "call_1", "function": {"name": "weather", "arguments": "{\\"ci"}},
      {"index": 1, "id": "call_2", "function": {"name": "time", "arguments": ""}}]}}]}))

    chunk.tool_calls.keys.should eq([0_i64, 1_i64])
    first = chunk.tool_calls[0].not_nil!
    first.provider_call_id.should eq("call_1")
    first.name.should eq("weather")
    first.arguments_fragment.should eq(%({"ci))
    chunk.tool_calls[1].not_nil!.arguments_fragment.should eq("")
  end

  it "reads citations from annotations and from the root of the event" do
    annotated = build_chunk(%({"choices": [{"delta": {"annotations": [
      {"url_citation": {"url": "https://a.example", "start_index": 0, "end_index": 5}}]}}]}))
    rooted = build_chunk(%({"choices": [{"delta": {"content": "Hi"}}], "citations": ["https://b.example"]}))

    annotated.citations.map(&.url).should eq(["https://a.example"])
    annotated.citations.first.text.should be_nil
    rooted.citations.map(&.url).should eq(["https://b.example"])
  end

  describe "#stream_response" do
    it "assembles the message from text deltas and the usage chunk" do
      message, chunks = stream(FakeLLM.stream(
        {model: "gpt-4o", choices: [{delta: {role: "assistant", content: "Hel"}}]},
        {model: "gpt-4o", choices: [{delta: {content: "lo"}}]},
        {model: "gpt-4o", choices: [{delta: {} of String => String, finish_reason: "stop"}]},
        {model: "gpt-4o", choices: [] of String, usage: {prompt_tokens: 3, completion_tokens: 5}}))

      chunks.compact_map(&.content).join.should eq("Hello")
      message.content.should eq("Hello")
      message.model.should eq("gpt-4o")
      message.finish_reason.should eq("stop")
      message.tokens.input.should eq(3)
      message.tokens.output.should eq(5)
    end

    it "posts a streaming payload that asks for usage" do
      OpenAISpec.with_server(FakeLLM.stream({choices: [{delta: {content: "Hi"}}]})) do |provider, requests|
        provider.complete([OpenAISpec.user("Hi")], tools: OpenAISpec.tools, temperature: nil, model: OpenAISpec.model,
          protocol: "chat_completions") { |_chunk| }

        payload = JSON.parse(requests.first.body)
        requests.first.resource.should eq("/v1/chat/completions")
        payload["stream"].should eq(true)
        payload["stream_options"]["include_usage"].should eq(true)
      end
    end

    it "assembles tool calls from interleaved argument fragments" do
      message, _chunks = stream(FakeLLM.stream(
        {choices: [{delta: {tool_calls: [
          {index: 0, id: "call_1", type: "function", function: {name: "weather", arguments: ""}},
          {index: 1, id: "call_2", type: "function", function: {name: "time", arguments: ""}},
        ]}}]},
        {choices: [{delta: {tool_calls: [{index: 1, function: {arguments: "{\"zone\":"}}]}}]},
        {choices: [{delta: {tool_calls: [{index: 0, function: {arguments: "{\"city\":\"Rome\"}"}}]}}]},
        {choices: [{delta: {tool_calls: [{index: 1, function: {arguments: "\"UTC\"}"}}]}}]},
        {choices: [{delta: {} of String => String, finish_reason: "tool_calls"}]}))

      calls = message.tool_calls.values
      calls.map(&.name).should eq(%w[weather time])
      calls.map(&.provider_call_id).should eq(%w[call_1 call_2])
      calls[0].arguments.should eq({"city" => JSON::Any.new("Rome")})
      calls[1].arguments.should eq({"zone" => JSON::Any.new("UTC")})
      message.finish_reason.should eq("tool_calls")
    end

    it "raises the error an event reports mid-stream" do
      expect_raises(CrystalLLM::RateLimitError, "Slow down") do
        stream(FakeLLM.stream(
          {choices: [{delta: {content: "Hel"}}]},
          {error: {type: "rate_limit_exceeded", message: "Slow down"}}))
      end
    end

    it "surfaces the provider message for a failed streaming response with a string error value" do
      expect_raises(CrystalLLM::Error, /not available in your region/) do
        stream(FakeLLM.json({error: "The model foo is not available in your region."}, status: 404))
      end
    end
  end

  describe "#parse_streaming_error" do
    it "parses typed error objects" do
      streaming_error({error: {type: "rate_limit_exceeded", message: "Slow down"}}).should eq({429, "Slow down"})
    end

    it "reads the status from a string code when the type does not carry it" do
      status, _ = streaming_error({error: {type: "tokens", code: "rate_limit_exceeded", message: "Slow down"}})
      auth_status, _ = streaming_error(
        {error: {type: "invalid_request_error", code: "invalid_api_key", message: "Bad key"}})

      [status, auth_status].should eq([429, 401])
    end

    it "reports a 500 for server errors" do
      streaming_error({error: {type: "server_error", message: "Internal error"}}).should eq({500, "Internal error"})
    end

    it "reads the HTTP status from a numeric code" do
      streaming_error({error: {code: 502, message: "Provider returned error"}})
        .should eq({502, "Provider returned error"})
    end

    it "reports a 401 for authentication errors" do
      streaming_error({error: {type: "authentication_error", message: "Authentication Fails"}})[0].should eq(401)
    end

    it "reports the server-side status for overloaded and unavailable services" do
      statuses = %w[overloaded_error service_unavailable].map do |type|
        streaming_error({error: {type: type, message: "Try again later"}})[0]
      end

      statuses.should eq([529, 503])
    end

    it "falls back to a 400 for other typed error objects" do
      streaming_error({error: {type: "invalid_request_error", message: "Bad request"}}).should eq({400, "Bad request"})
    end

    it "handles a body that parses to a bare JSON string" do
      protocol.streaming_error(%("The model foo is not available in your region (error)."))
        .should eq({nil, "The model foo is not available in your region (error)."})
    end

    it "handles a string error value" do
      streaming_error({error: "The model foo is not available in your region."})
        .should eq({nil, "The model foo is not available in your region."})
    end
  end
end
