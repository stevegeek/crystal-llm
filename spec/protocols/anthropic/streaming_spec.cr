# ported from spec/ruby_llm/protocols/anthropic/streaming_spec.rb @ ruby_llm 2.3.0
#
# Where ruby_llm stubs HTTP, the events here come from a server on 127.0.0.1
# through the real transport and the Anthropic provider.
require "../anthropic_helper"

private def j(text : String) : JSON::Any
  AnthropicSpec.j(text)
end

private def chunk(protocol, event : String) : CrystalLLM::Chunk
  AnthropicSpec.chunk(event, protocol)
end

private def block_start(index : Int32, block : String) : String
  %({"type": "content_block_start", "index": #{index}, "content_block": #{block}})
end

private def delta(index : Int32, delta : String) : String
  %({"type": "content_block_delta", "index": #{index}, "delta": #{delta}})
end

private def text_delta(index : Int32, text : String) : String
  delta(index, %({"type": "text_delta", "text": #{text.to_json}}))
end

private def input_json(index : Int32, partial_json : String) : String
  delta(index, %({"type": "input_json_delta", "partial_json": #{partial_json.to_json}}))
end

private def signature_delta(index : Int32, signature : String) : String
  delta(index, %({"type": "signature_delta", "signature": #{signature.to_json}}))
end

private def block_stop(index : Int32) : String
  %({"type": "content_block_stop", "index": #{index}})
end

private MESSAGE_START = %({"type": "message_start", "message": {"model": "claude-sonnet-4-5", "usage": {}}})
private MESSAGE_STOP  = %({"type": "message_stop"})
private SEARCH        = %({"type": "server_tool_use", "id": "srv_1", "name": "web_search"})

private CITATION = %({"type": "char_location", "cited_text": "Matz created Ruby in 1995", "document_index": 0,
  "document_title": "facts.txt", "start_char_index": 0, "end_char_index": 25})

# A whole streamed turn with *events* in it.
private def turn(stop_reason : String, *events : String) : FakeLLM::Reply
  AnthropicSpec.sse([MESSAGE_START] + events.to_a +
                    [%({"type": "message_delta", "delta": {"stop_reason": "#{stop_reason}"}, "usage": {}}), MESSAGE_STOP])
end

# Counts how often it ran.
private class UnrunnableWeather < CrystalLLM::Tool
  description "Returns the weather in a city"
  parameter :city, description: "City name"

  getter runs = 0

  def self.tool_name : String
    "weather"
  end

  def execute(city : String)
    @runs += 1
    "ran for #{city}"
  end
end

private CITED_BLOCKS = [
  {"Matz made Ruby.", true},
  {" ", false},
  {"It dates from 1995.", true},
]

private def cited_events : Array(String)
  CITED_BLOCKS.each_with_index.flat_map do |(text, cited), index|
    events = [block_start(index, %({"type": "text", "text": ""}))]
    events << delta(index, %({"type": "citations_delta", "citation": #{CITATION}})) if cited
    events << text_delta(index, text)
    events << block_stop(index)
    events
  end.to_a
end

private def stream_failing_with(type : String, message : String) : Nil
  events = [
    %({"type": "message_start", "message": {"id": "msg_1", "type": "message", "role": "assistant", "content": [],
       "model": "claude-sonnet-4-5", "usage": {"input_tokens": 12, "output_tokens": 1}}}),
    %({"type": "error", "error": {"type": #{type.to_json}, "message": #{message.to_json}}}),
  ]
  AnthropicSpec.with_server(AnthropicSpec.sse(events)) do |provider, _requests|
    provider.complete([AnthropicSpec.user("Hello")], tools: AnthropicSpec.tools, temperature: nil,
      model: AnthropicSpec.model) { |_chunk| }
  end
end

describe CrystalLLM::Protocols::Anthropic::Streaming do
  it "normalizes the stop_reason of message_delta events" do
    event = %({"type": "message_delta", "delta": {"stop_reason": "end_turn"}, "usage": {"output_tokens": 10}})

    chunk(AnthropicSpec.protocol, event).finish_reason.should eq("stop")
  end

  it "reads thinking token counts from message_delta usage" do
    event = %({"type": "message_delta", "delta": {"stop_reason": "end_turn"},
               "usage": {"output_tokens": 10, "output_tokens_details": {"thinking_tokens": 7}}})

    chunk(AnthropicSpec.protocol, event).tokens.thinking.should eq(7)
  end

  it "reads every spelling of the thinking count the sync parser reads" do
    usages = [%({"output_tokens_details": {"reasoning_tokens": 7}}), %({"thinking_tokens": 7}),
              %({"reasoning_tokens": 7})]

    counts = usages.map do |usage|
      chunk(AnthropicSpec.protocol, %({"type": "message_delta", "delta": {}, "usage": #{usage}})).tokens.thinking
    end

    counts.should eq([7, 7, 7])
  end

  it "reports the cumulative input tokens from message_delta usage" do
    message = AnthropicSpec.accumulate([
      %({"type": "message_start", "message": {"model": "claude-haiku-4-5",
         "usage": {"input_tokens": 2225, "output_tokens": 1}}}),
      %({"type": "message_delta", "delta": {"stop_reason": "end_turn"},
         "usage": {"input_tokens": 11715, "output_tokens": 310}}),
    ])

    {message.tokens.input, message.tokens.output}.should eq({11_715, 310})
    message.model.should eq("claude-haiku-4-5")
  end

  it "keeps the message_start input tokens when message_delta omits them" do
    message = AnthropicSpec.accumulate([
      %({"type": "message_start", "message": {"model": "claude-haiku-4-5",
         "usage": {"input_tokens": 25, "output_tokens": 1}}}),
      %({"type": "message_delta", "delta": {"stop_reason": "end_turn"}, "usage": {"output_tokens": 12}}),
    ])

    {message.tokens.input, message.tokens.output}.should eq({25, 12})
  end

  it "reads the cache write lifetimes and the server tool counts from message_start usage" do
    event = %({"type": "message_start", "message": {"model": "claude-sonnet-4-5", "usage": {
      "input_tokens": 3, "cache_creation_input_tokens": 300, "cache_read_input_tokens": 9,
      "cache_creation": {"ephemeral_5m_input_tokens": 100, "ephemeral_1h_input_tokens": 200},
      "server_tool_use": {"web_search_requests": 1}}}})

    tokens = chunk(AnthropicSpec.protocol, event).tokens

    tokens.cache_write_by_ttl.should eq({"5m" => 100, "1h" => 200})
    {tokens.cache_write, tokens.cache_read}.should eq({300, 9})
    tokens.server_tool_use.should eq({"web_search_requests" => 1})
  end

  it "appends streamed text to its content block" do
    protocol = AnthropicSpec.protocol
    chunk(protocol, block_start(0, %({"type": "text", "text": ""})))
    chunk(protocol, text_delta(0, "Hello"))
    chunk(protocol, text_delta(0, ", world"))

    protocol.stream_block(0).not_nil!["text"].should eq("Hello, world")
  end

  it "streams thinking text and its signature as thinking, not content" do
    protocol = AnthropicSpec.protocol
    thinking = chunk(protocol, delta(0, %({"type": "thinking_delta", "thinking": "Hmm"})))
    signature = chunk(protocol, signature_delta(0, "sig"))
    text = chunk(protocol, text_delta(0, "Hi"))

    {thinking.content, thinking.thinking.not_nil!.text, thinking.thinking.not_nil!.signature}.should eq(
      {nil, "Hmm", nil})
    {signature.content, signature.thinking.not_nil!.text, signature.thinking.not_nil!.signature}.should eq(
      {nil, "", "sig"})
    text.thinking.should be_nil
    text.citations.should be_empty
    text.content.should eq("Hi")
    text.role.should eq("assistant")
  end

  it "keeps redacted thinking distinct from omitted thinking" do
    message = AnthropicSpec.accumulate([%({"type": "message_start"}),
                                        block_start(0, %({"type": "redacted_thinking", "data": "redacted-thinking"})),
                                        block_stop(0), MESSAGE_STOP])

    message.thinking.not_nil!.text.should be_nil
    message.thinking.not_nil!.signature.should eq("redacted-thinking")
  end

  it "preserves omitted thinking through stream accumulation" do
    message = AnthropicSpec.accumulate([%({"type": "message_start"}),
                                        block_start(0, %({"type": "thinking", "thinking": "", "signature": ""})),
                                        signature_delta(0, "thinking-signature"), block_stop(0), MESSAGE_STOP])

    message.thinking.not_nil!.text.should eq("")
    message.thinking.not_nil!.signature.should eq("thinking-signature")
  end

  it "prefers a thinking signature over redacted thinking that streamed first" do
    message = AnthropicSpec.accumulate([%({"type": "message_start"}),
                                        block_start(0, %({"type": "redacted_thinking", "data": "redacted-thinking"})),
                                        block_start(1, %({"type": "thinking", "thinking": "", "signature": ""})),
                                        signature_delta(1, "thinking-signature"), MESSAGE_STOP])

    message.thinking.not_nil!.signature.should eq("thinking-signature")
  end

  it "starts each streamed message of a pause_turn continuation with no blocks" do
    protocol = AnthropicSpec.protocol
    events = ->(index : Int32, block : String, partial_json : String) do
      [MESSAGE_START, block_start(index, block), input_json(index, partial_json), block_stop(index),
       MESSAGE_STOP].map { |event| chunk(protocol, event) }.last
    end
    search = %({"type": "server_tool_use", "id": "srv_1", "name": "web_search", "input": {}})
    tool = %({"type": "tool_use", "id": "tool_1", "name": "lookup", "input": {}})

    first = events.call(0, search, %({"query":"ruby"}))
    second = events.call(1, tool, "")

    first.raw_content.should eq(j(%([{"type": "server_tool_use", "id": "srv_1", "name": "web_search",
                                      "input": {"query": "ruby"}}])))
    first.server_tool_calls.map(&.id).should eq(%w[srv_1])
    second.raw_content.should be_nil
    second.server_tool_calls.should be_empty
    protocol.stream_json_keys.should eq([1])
  end

  describe "a pause_turn continuation that ends in cited text" do
    search = %({"type": "server_tool_use", "id": "srv_1", "name": "web_search", "input": {}})
    citation = %({"type": "web_search_result_location", "url": "https://a.example", "cited_text": "two"})
    text = %({"type": "text", "text": "two", "citations": [#{citation}]})

    it "keeps the citations for replay" do
      AnthropicSpec.with_chat(FakeLLM.json(%({"content": [#{search}], "stop_reason": "pause_turn"})),
        FakeLLM.json(%({"content": [#{text}], "stop_reason": "end_turn"}))) do |chat, _requests|
        chat.ask("Search").raw_content.should eq(j("[#{search}, #{text}]"))
      end
    end

    it "keeps the citations of a streamed continuation for replay" do
      first = turn("pause_turn", block_start(0, search), block_stop(0))
      last = turn("end_turn", block_start(0, %({"type": "text", "text": ""})),
        delta(0, %({"type": "citations_delta", "citation": #{citation}})), text_delta(0, "two"), block_stop(0))
      AnthropicSpec.with_chat(first, last) do |chat, _requests|
        chat.ask("Search") { |_chunk| }.raw_content.should eq(j("[#{search}, #{text}]"))
      end
    end
  end

  describe "a stream that never matched its schema" do
    weather = %({"type": "tool_use", "id": "toolu_1", "name": "weather", "input": {}})

    it "runs none of the tool calls, finished or left open" do
      search = %({"type": "server_tool_use", "id": "srv_1", "name": "web_search", "input": {}})
      reply = turn("schema_enforcement_failed", block_start(0, search), block_stop(0),
        block_start(1, weather), input_json(1, %({"city":"Rome"})), block_stop(1),
        block_start(2, %({"type": "tool_use", "id": "toolu_2", "name": "weather", "input": {}})),
        input_json(2, %({"ci)))
      AnthropicSpec.with_chat(reply) do |chat, requests|
        tool = UnrunnableWeather.new
        message = chat.with_tools(tool).ask("Weather in Rome?") { |_chunk| }

        message.finish_reason.should eq("schema_enforcement_failed")
        message.tool_calls.should be_empty
        message.raw_content.should eq(j("[#{search}]"))
        tool.runs.should eq(0)
        requests.size.should eq(1)
      end
    end

    it "runs no tool call of a stream without server tools" do
      reply = turn("schema_enforcement_failed", block_start(0, weather), input_json(0, %({"city":"Rome"})),
        block_stop(0))
      AnthropicSpec.with_chat(reply) do |chat, requests|
        tool = UnrunnableWeather.new
        message = chat.with_tools(tool).ask("Weather in Rome?") { |_chunk| }

        message.finish_reason.should eq("schema_enforcement_failed")
        message.tool_calls.should be_empty
        message.raw_content.should be_nil
        tool.runs.should eq(0)
        requests.size.should eq(1)
      end
    end
  end

  describe "a turn that starts with an MCP server tool list" do
    listing = %({"type": "mcp_tool_listing", "mcp_server_name": "docs",
      "tools": [{"name": "search", "description": "Searches", "input_schema": {"type": "object"}}]})
    text = %({"type": "text", "text": "hello"})

    it "keeps the list of a turn that called no tool and replays it unchanged" do
      reply = FakeLLM.json(%({"content": [#{listing}, #{text}], "stop_reason": "end_turn"}))
      AnthropicSpec.with_chat(reply) do |chat, _requests|
        response = chat.ask("Hi")

        response.raw_content.should eq(j("[#{listing}, #{text}]"))
        response.server_tool_calls.should be_empty
        JSON.parse(chat.render.to_json)["messages"].as_a.last.should eq(
          j(%({"role": "assistant", "content": [#{listing}, #{text}]})))
      end
    end

    it "keeps the list of a streamed turn" do
      reply = turn("end_turn", block_start(0, listing), block_stop(0),
        block_start(1, %({"type": "text", "text": ""})), text_delta(1, "hello"), block_stop(1))
      AnthropicSpec.with_chat(reply) do |chat, _requests|
        chat.ask("Hi") { |_chunk| }.raw_content.should eq(j("[#{listing}, #{text}]"))
      end
    end
  end

  describe "content block reconstruction" do
    it "assembles tool input from a stream that sent no message_start" do
      protocol = AnthropicSpec.protocol
      chunk(protocol, block_start(0, SEARCH))
      chunk(protocol, input_json(0, %({"query":)))
      chunk(protocol, input_json(0, %("ruby"})))
      chunk(protocol, block_stop(0))

      protocol.stream_block(0).not_nil!["input"].should eq(j(%({"query": "ruby"})))
    end

    it "keeps an empty input object for a tool that streamed no input" do
      protocol = AnthropicSpec.protocol
      chunk(protocol, block_start(0, SEARCH))
      chunk(protocol, block_stop(0))

      protocol.stream_block(0).not_nil!["input"].should eq(j("{}"))
    end

    it "falls back to the starting input when the streamed input is not JSON" do
      protocol = AnthropicSpec.protocol
      chunk(protocol, block_start(0, %({"type": "server_tool_use", "id": "srv_1", "name": "web_search",
                                        "input": {"q": 1}})))
      chunk(protocol, block_start(1, %({"type": "server_tool_use", "id": "srv_2", "name": "web_search"})))
      chunk(protocol, input_json(0, %({"query":)))
      chunk(protocol, input_json(1, %({"query":)))
      chunk(protocol, block_stop(0))
      chunk(protocol, block_stop(1))

      {protocol.stream_block(0).not_nil!["input"], protocol.stream_block(1).not_nil!["input"]}.should eq(
        {j(%({"q": 1})), j("{}")})
    end

    it "ignores a delta for a block that never started" do
      protocol = AnthropicSpec.protocol

      chunk(protocol, input_json(3, "{}"))
      chunk(protocol, text_delta(3, "Hi")).content.should eq("Hi")
      protocol.stream_block(3).should be_nil
    end

    it "reports the reconstructed blocks only when the message stops" do
      protocol = AnthropicSpec.protocol
      chunk(protocol, block_start(0, %({"type": "server_tool_use", "id": "srv_1", "name": "web_search",
                                        "input": {}})))

      stopped = chunk(protocol, block_stop(0))

      stopped.raw_content.should be_nil
      stopped.server_tool_calls.should be_empty
      chunk(protocol, MESSAGE_STOP).server_tool_calls.map(&.id).should eq(%w[srv_1])
    end
  end

  describe "citations" do
    it "streams a citation once the text it supports is complete" do
      protocol = AnthropicSpec.protocol
      chunks = cited_events.first(4).map { |event| chunk(protocol, event) }

      chunks.first(3).flat_map(&.citations).should be_empty
      chunks.last.citations.map(&.to_h).should eq([j(%({"title": "facts.txt", "text": "Matz made Ruby.",
        "cited_text": "Matz created Ruby in 1995", "start_index": 0, "end_index": 15, "source_index": 0})).as_h])
    end

    it "gives streamed citations the spans of the complete response" do
      protocol = AnthropicSpec.protocol
      blocks = CITED_BLOCKS.map do |(text, cited)|
        cited ? %({"type": "text", "text": #{text.to_json}, "citations": [#{CITATION}]}) : %({"type": "text", "text": #{text.to_json}})
      end
      complete = AnthropicSpec.parse(AnthropicSpec.body("[#{blocks.join(", ")}]"))
      streamed = AnthropicSpec.accumulate(cited_events, protocol)

      streamed.citations.map(&.text).should eq(["Matz made Ruby.", "It dates from 1995."])
      streamed.citations.map(&.to_h).should eq(complete.citations.map(&.to_h))
      streamed.content.should eq("Matz made Ruby. It dates from 1995.")
    end

    it "ignores a citation delta without a citation" do
      protocol = AnthropicSpec.protocol
      chunks = [block_start(0, %({"type": "text", "text": ""})), delta(0, %({"type": "citations_delta"})),
                block_stop(0)].map { |event| chunk(protocol, event) }

      chunks.flat_map(&.citations).should be_empty
    end
  end

  it "reads no tool call from a text delta" do
    chunk(AnthropicSpec.protocol, text_delta(0, "Hi")).tool_calls.should be_empty
  end

  it "keeps interleaved parallel tool calls apart by their content block index" do
    message = AnthropicSpec.accumulate([
      MESSAGE_START,
      block_start(0, %({"type": "tool_use", "id": "toolu_1", "name": "weather", "input": {}})),
      block_start(1, %({"type": "tool_use", "id": "toolu_2", "name": "time", "input": {}, "toolset_name": "browser"})),
      input_json(0, %({"city":)),
      input_json(1, %({"zone":"UTC"})),
      input_json(0, %("Rome"})),
      block_stop(0), block_stop(1),
      %({"type": "message_delta", "delta": {"stop_reason": "tool_use"}, "usage": {"output_tokens": 9}}),
      MESSAGE_STOP,
    ])

    message.finish_reason.should eq("tool_calls")
    message.tool_calls.keys.should eq(%w[toolu_1 toolu_2])
    message.tool_calls["toolu_1"].not_nil!.arguments.should eq({"city" => JSON::Any.new("Rome")})
    message.tool_calls["toolu_2"].not_nil!.arguments.should eq({"zone" => JSON::Any.new("UTC")})
    message.tool_calls["toolu_2"].not_nil!.namespace.should eq("browser")
    message.raw_content.should be_nil
  end

  it "sends Accept-Encoding: identity on streaming requests, and streams to the endpoint of completions" do
    AnthropicSpec.with_server(AnthropicSpec.sse([MESSAGE_START, MESSAGE_STOP])) do |provider, requests|
      provider.complete([AnthropicSpec.user("hi")], tools: AnthropicSpec.tools, temperature: nil,
        model: AnthropicSpec.model) { |_chunk| }

      requests.first.headers["Accept-Encoding"].should eq("identity")
      requests.first.resource.should eq("/v1/messages")
      JSON.parse(requests.first.body)["stream"].should eq(true)
    end
    AnthropicSpec.protocol.stream_url.should eq("v1/messages")
  end

  describe "#parse_streaming_error" do
    it "parses typed error objects" do
      AnthropicSpec.protocol.streaming_error(
        %({"type": "error", "error": {"type": "overloaded_error", "message": "Overloaded"}})).should eq(
        {529, "Overloaded"})
    end

    it "gives each documented error type its HTTP status" do
      statuses = {
        "invalid_request_error" => 400, "authentication_error" => 401, "billing_error" => 402,
        "permission_error" => 403, "not_found_error" => 404, "request_too_large" => 413,
        "rate_limit_error" => 429, "api_error" => 500, "timeout_error" => 504, "overloaded_error" => 529,
      }

      statuses.each do |type, status|
        AnthropicSpec.protocol.streaming_error(
          %({"type": "error", "error": {"type": "#{type}", "message": "Failed"}})).should eq({status, "Failed"})
      end
    end

    it "ignores an event that is not an error" do
      AnthropicSpec.protocol.streaming_error(%({"type": "ping"})).should be_nil
    end

    it "falls back to a 500 for an error type it does not know" do
      AnthropicSpec.protocol.streaming_error(
        %({"type": "error", "error": {"type": "brand_new_error", "message": "Failed"}})).should eq({500, "Failed"})
    end

    it "handles a string error value" do
      AnthropicSpec.protocol.streaming_error(%({"type": "error", "error": "Overloaded"})).should eq(
        {500, "Overloaded"})
    end

    it "ignores a body that parses to a bare JSON string" do
      AnthropicSpec.protocol.streaming_error(%("model unavailable (type: error)")).should be_nil
    end
  end

  describe "stream errors" do
    it "raises a rate limit reported in an error event" do
      message = "This request would exceed the rate limit for your organization of 50,000 input tokens per minute."

      expect_raises(CrystalLLM::RateLimitError, message) { stream_failing_with("rate_limit_error", message) }
    end

    it "raises a refused request reported in an error event as a bad request" do
      expect_raises(CrystalLLM::BadRequestError, "messages: at least one message is required") do
        stream_failing_with("invalid_request_error", "messages: at least one message is required")
      end
    end

    # From spec/ruby_llm/protocol/streaming_trailing_error_spec.rb.
    it "raises a bare JSON error that follows an event" do
      text = %({"type": "content_block_delta", "index": 0, "delta": {"type": "text_delta", "text": " Cui"}})
      body = "event: content_block_delta\ndata: #{text}\n\n" +
             %({"error": {"code": 500, "type": "server_error", "message": "Internal error encountered."}}\n)
      AnthropicSpec.with_server(FakeLLM::Reply.new(body: body, content_type: "text/event-stream")) do |provider, _|
        chunks = [] of String?

        expect_raises(CrystalLLM::ServerError, /Internal error encountered/) do
          provider.complete([AnthropicSpec.user("Hello")], tools: AnthropicSpec.tools, temperature: nil,
            model: AnthropicSpec.model) { |chunk| chunks << chunk.content }
        end
        chunks.should eq([" Cui"])
      end
    end
  end

  it "raises ToolCallTruncatedError when max_tokens cuts off a tool call" do
    protocol = AnthropicSpec.protocol
    accumulator = CrystalLLM::Protocol::StreamAccumulator.new
    [MESSAGE_START,
     block_start(0, %({"type": "tool_use", "id": "toolu_1", "name": "move", "input": {}})),
     input_json(0, %({"from":"a.txt","to)),
     %({"type": "message_delta", "delta": {"stop_reason": "max_tokens"}, "usage": {"output_tokens": 64}}),
     MESSAGE_STOP].each { |event| accumulator.add(chunk(protocol, event)) }

    expect_raises(CrystalLLM::ToolCallTruncatedError) { accumulator.to_message(nil) }
  end
end
