# ported from spec/ruby_llm/protocols/responses/streaming_spec.rb @ ruby_llm 2.3.0
#
# Where ruby_llm stubs `stream_events`, the events here come from a server on
# 127.0.0.1 through the real transport.
require "../responses_helper"

private def j(text : String) : JSON::Any
  ResponsesSpec.json(text)
end

private def build_chunk(event : String, protocol = ResponsesSpec.protocol) : CrystalLLM::Chunk
  protocol.build_chunk(j(event).as_h)
end

private def text_part_added(output_index : Int32, content_index : Int32 = 0) : String
  {type: "response.content_part.added", output_index: output_index, content_index: content_index,
   part: {type: "output_text", text: ""}}.to_json
end

private def text_delta(output_index : Int32, delta : String, content_index : Int32 = 0) : String
  {type: "response.output_text.delta", output_index: output_index, content_index: content_index,
   delta: delta}.to_json
end

private def accumulate(events : Array(String)) : CrystalLLM::Message
  ResponsesSpec.accumulate(events)
end

private def streaming_error(payload) : {Int32?, String?}
  ResponsesSpec.protocol.streaming_error(payload.to_json).not_nil!
end

private FUNCTION_ITEM = %({"type": "function_call", "call_id": "call_1", "name": "weather", "arguments": ""})

private def function_item(fields : String = "{}") : String
  j(FUNCTION_ITEM).as_h.merge(j(fields).as_h).to_json
end

private COMPLETED = %({"type": "response.completed"})

private INCOMPLETE = %({"type": "response.incomplete", "response": {"status": "incomplete", "output": [],
  "incomplete_details": {"reason": "max_output_tokens"}}})

describe CrystalLLM::Protocols::Responses::Streaming do
  it "keeps the raw output when a streamed function_call carries a tool-search namespace" do
    item = %({"type": "function_call", "call_id": "c1", "name": "weather_lookup", "arguments": "{}",
              "namespace": "weather_lookup"})
    chunk = build_chunk(%({"type": "response.completed", "response": {"output": [#{item}],
                           "status": "completed"}}))

    chunk.raw_content.should eq(j("[#{item}]"))
  end

  it "keeps the namespace while accumulating function arguments" do
    item = %({"type": "function_call", "call_id": "c1", "name": "lookup", "namespace": "crm", "arguments": ""})
    message = accumulate([
      %({"type": "response.output_item.added", "output_index": 0, "item": #{item}}),
      %({"type": "response.function_call_arguments.delta", "output_index": 0, "delta": "{}"}),
    ])

    call = message.tool_calls.values.first
    call.namespace.should eq("crm")
    call.arguments.should be_empty
  end

  it "keeps the raw output when a streamed response holds several reasoning items" do
    output = %([
      {"type": "reasoning", "id": "rs_1", "encrypted_content": "first", "summary": []},
      {"type": "message", "content": [{"type": "output_text", "text": "Checking."}]},
      {"type": "reasoning", "id": "rs_2", "encrypted_content": "second", "summary": []}
    ])
    chunk = build_chunk(%({"type": "response.completed", "response": {"output": #{output},
                           "status": "completed"}}))

    chunk.raw_content.should eq(j(output))
  end

  it "keeps the phase of a streamed message without its raw output" do
    output = %([
      {"type": "reasoning", "id": "rs_1", "encrypted_content": "only", "summary": []},
      {"type": "message", "role": "assistant", "phase": "commentary",
       "content": [{"type": "output_text", "text": "Checking."}]}
    ])
    chunk = build_chunk(%({"type": "response.completed", "response": {"output": #{output},
                           "status": "completed"}}))

    chunk.phase.should eq("commentary")
    chunk.raw_content.should be_nil
  end

  it "streams output text deltas as content" do
    chunk = build_chunk(%({"type": "response.output_text.delta", "delta": "Hel"}))

    chunk.content.should eq("Hel")
    chunk.role.should eq("assistant")
  end

  it "builds an empty chunk for an event it has no use for" do
    chunk = build_chunk(%({"type": "response.created", "response": {"id": "resp_1"}}))

    chunk.content.should be_nil
    chunk.tool_calls.should be_empty
    chunk.finish_reason.should be_nil
  end

  it "separates the text of a later message item from the one before it" do
    events = [text_part_added(0), text_delta(0, "Checking."), text_part_added(1), text_delta(1, "## Answer")]

    accumulate(events).content.should eq("Checking.\n\n## Answer")
  end

  it "starts the first text part without a separator" do
    build_chunk(text_part_added(0)).content.should be_nil
  end

  it "joins the text parts of one message item without a separator" do
    events = [text_part_added(0), text_delta(0, "Hello"), text_part_added(0, 1), text_delta(0, " world", 1)]

    accumulate(events).content.should eq("Hello world")
  end

  it "separates only the items that carry text" do
    events = [
      %({"type": "response.output_item.added", "output_index": 0, "item": {"type": "message"}}),
      %({"type": "response.output_item.added", "output_index": 1, "item": {"type": "reasoning"}}),
      %({"type": "response.content_part.added", "output_index": 1, "content_index": 0,
         "part": {"type": "reasoning_text", "text": ""}}),
      %({"type": "response.output_item.added", "output_index": 2, "item": {"type": "message"}}),
      text_part_added(2), text_delta(2, "## Answer"),
    ]

    accumulate(events).content.should eq("## Answer")
  end

  it "places citations of a later message item past the separator" do
    events = [
      text_part_added(0), text_delta(0, "Café. "),
      text_part_added(1), text_delta(1, "Read "), text_part_added(1, 1), text_delta(1, "Ruby", 1),
      %({"type": "response.output_text.annotation.added", "output_index": 1, "content_index": 1,
         "annotation": {"type": "url_citation", "url": "https://ruby-lang.org", "start_index": 0,
                        "end_index": 4}}),
    ]

    message = accumulate(events)
    citation = message.citations.first

    citation.start_index.should eq(13)
    citation.end_index.should eq(17)
    message.content.not_nil![13...17].should eq("Ruby")
  end

  it "starts every stream without a separator" do
    events = [text_part_added(0), text_delta(0, "Checking."), text_part_added(1), text_delta(1, "Ruby"), COMPLETED]
    ResponsesSpec.with_server(ResponsesSpec.sse(events), content_type: "text/event-stream") do |base, requests|
      protocol = ResponsesSpec.protocol(ResponsesSpec.openai(base))

      2.times do
        protocol.stream_response(CrystalLLM::Protocol::Payload.new) { }.content.should eq("Checking.\n\nRuby")
      end
      requests.map(&.resource).should eq(["/v1/responses", "/v1/responses"])
    end
  end

  it "streams refusal deltas as content" do
    chunk = build_chunk(%({"type": "response.refusal.delta", "delta": "I cannot help"}))

    chunk.content.should eq("I cannot help")
  end

  it "streams file citations with their source identities" do
    chunk = build_chunk(%({"type": "response.output_text.annotation.added",
      "annotation": {"type": "file_citation", "file_id": "file_facts", "filename": "facts.pdf", "index": 0}}))

    chunk.citations.first.source_id.should eq("file_facts")
    chunk.citations.first.title.should eq("facts.pdf")
    chunk.citations.first.source_index.should eq(0)
  end

  it "keeps streamed citation positions across output parts without duplicating final annotations" do
    citation = %({"type": "container_file_citation", "container_id": "container_1", "file_id": "file_report",
                    "filename": "report.txt", "start_index": 0, "end_index": 4})
    events = [
      text_part_added(0), text_delta(0, "Café. "),
      text_part_added(1), text_delta(1, "Read "), text_part_added(1, 1), text_delta(1, "Ruby", 1),
      %({"type": "response.output_text.annotation.added", "output_index": 1, "content_index": 1,
         "annotation": #{citation}}),
      %({"type": "response.completed", "response": {"status": "completed", "output": [
        {"type": "message", "content": [{"type": "output_text", "text": "Café. "}]},
        {"type": "message", "content": [
          {"type": "output_text", "text": "Read "},
          {"type": "output_text", "text": "Ruby", "annotations": [#{citation}]}
        ]}
      ]}}),
    ]

    citations = accumulate(events).citations

    citations.size.should eq(1)
    citations.first.source_id.should eq("file_report")
    citations.first.start_index.should eq(13)
    citations.first.end_index.should eq(17)
    citations.first.text.should eq("Ruby")
  end

  [true, false].each do |incremental|
    it "places final citations against emitted text with incremental annotations #{incremental}" do
      tail = "\u{E200}cite\u{E202}turn0search0\u{E201}. Ruby"
      raw = "Read #{tail}"
      cited = {type: "url_citation", url: "https://ruby-lang.org", start_index: raw.index("Ruby"),
               end_index: raw.size}
      events = [text_part_added(1), text_delta(1, "Read "), text_delta(1, tail)]
      if incremental
        events << {type: "response.output_text.annotation.added", output_index: 1, annotation: cited}.to_json
      end
      events << %({"type": "response.output_text.done", "output_index": 1})
      events << {type: "response.completed", response: {status: "completed", output: [
        {type: "reasoning"},
        {type: "message", content: [{type: "output_text", text: raw, annotations: [cited]}]},
      ]}}.to_json

      message = ResponsesSpec.stream(events).first

      message.content.should eq("Read . Ruby")
      message.citations.map { |citation| {citation.start_index, citation.end_index, citation.text} }
        .should eq([{7, 11, "Ruby"}])
    end
  end

  it "ignores non-message items before mapping final-only annotations" do
    chunk = build_chunk(%({"type": "response.completed", "response": {"output": [
      {"type": "reasoning", "summary": []},
      {"type": "message", "content": [{"type": "output_text", "text": "Ruby", "annotations": [
        {"type": "url_citation", "url": "https://ruby-lang.org", "start_index": 0, "end_index": 4}]}]}]}}))

    chunk.citations.first.start_index.should eq(0)
    chunk.citations.first.end_index.should eq(4)
  end

  it "raises when the stream ends before the response finishes" do
    expect_raises(CrystalLLM::ConnectionError) { ResponsesSpec.stream([text_delta(0, "Half")]) }
  end

  it "reads citations included only in the completed response" do
    chunk = build_chunk(%({"type": "response.completed", "response": {"status": "completed", "output": [
      {"type": "message", "content": [{"type": "output_text", "text": "Ruby", "annotations": [
        {"type": "file_citation", "file_id": "file_facts", "filename": "facts.pdf", "index": 0}]}]}]}}))

    chunk.citations.first.source_id.should eq("file_facts")
    chunk.citations.first.title.should eq("facts.pdf")
  end

  it "resets citation positions when the protocol starts another stream" do
    events = [
      %({"type": "response.output_text.delta", "output_index": 0, "delta": "Read "}),
      %({"type": "response.output_text.delta", "output_index": 1, "delta": "Ruby"}),
      %({"type": "response.output_text.annotation.added", "output_index": 1,
         "annotation": {"type": "url_citation", "url": "https://ruby-lang.org", "start_index": 0,
                        "end_index": 4}}),
      COMPLETED,
    ]
    ResponsesSpec.with_server(ResponsesSpec.sse(events), content_type: "text/event-stream") do |base, _requests|
      protocol = ResponsesSpec.protocol(ResponsesSpec.openai(base))

      2.times do
        citation = protocol.stream_response(CrystalLLM::Protocol::Payload.new) { }.citations.first

        citation.start_index.should eq(5)
        citation.end_index.should eq(9)
        citation.text.should eq("Ruby")
      end
    end
  end

  it "drops citation markers split across streamed deltas" do
    deltas = ["Two are urgent \u{E200}ci", "te\u{E202}turn0vi", "ew0\u{E201}. Next \u{E200}cite\u{E202}tu"]
    events = deltas.map { |delta| {type: "response.output_text.delta", output_index: 0, delta: delta}.to_json }

    message, chunks = ResponsesSpec.stream(events + [COMPLETED])

    chunks.map(&.content).should eq(["Two are urgent", nil, ". Next", nil])
    message.content.should eq("Two are urgent. Next")
  end

  it "gives back held text that turns out not to be a citation marker" do
    events = [
      {type: "response.output_text.delta", output_index: 0, delta: "Odd \u{E200}text here"}.to_json,
      %({"type": "response.output_text.done", "output_index": 0}),
      %({"type": "response.output_text.delta", "output_index": 1, "delta": " and more"}),
      COMPLETED,
    ]

    ResponsesSpec.stream(events).first.content.should eq("Odd text here and more")
  end

  it "sends the text still held when the stream ends as a last chunk" do
    events = [{type: "response.output_text.delta", output_index: 0, delta: "Odd \u{E200}text"}.to_json,
              COMPLETED]

    message, chunks = ResponsesSpec.stream(events)

    chunks.map(&.content).should eq(["Odd", nil, " text"])
    message.content.should eq("Odd text")
  end

  it "places streamed citation spans against the text without citation markers" do
    events = [
      {type: "response.output_text.delta", output_index: 0,
       delta: "Matz \u{E200}cite\u{E202}turn0search0\u{E201}made Ruby"}.to_json,
      %({"type": "response.output_text.annotation.added", "output_index": 0,
         "annotation": {"type": "url_citation", "url": "https://ruby-lang.org", "start_index": 24,
                        "end_index": 33}}),
      COMPLETED,
    ]

    message = ResponsesSpec.stream(events).first

    message.content.should eq("Matz made Ruby")
    message.citations.first.start_index.should eq(5)
    message.citations.first.end_index.should eq(14)
    message.citations.first.text.should eq("made Ruby")
  end

  it "streams reasoning summary deltas as thinking" do
    chunk = build_chunk(%({"type": "response.reasoning_summary_text.delta", "delta": "hmm"}))

    chunk.thinking.not_nil!.text.should eq("hmm")
  end

  it "separates reasoning summary parts" do
    events = [
      %({"type": "response.reasoning_summary_part.added", "summary_index": 0}),
      %({"type": "response.reasoning_summary_text.delta", "delta": "**First summary**"}),
      %({"type": "response.reasoning_summary_part.added", "summary_index": 1}),
      %({"type": "response.reasoning_summary_text.delta", "delta": "**Second summary**"}),
    ]

    accumulate(events).thinking.not_nil!.text.should eq("**First summary**\n\n**Second summary**")
  end

  it "separates the summaries of two reasoning items, as the complete response does" do
    events = [
      %({"type": "response.reasoning_summary_part.added", "output_index": 0, "summary_index": 0}),
      %({"type": "response.reasoning_summary_text.delta", "delta": "one"}),
      %({"type": "response.reasoning_summary_part.added", "output_index": 1, "summary_index": 0}),
      %({"type": "response.reasoning_summary_text.delta", "delta": "two"}),
    ]

    accumulate(events).thinking.not_nil!.text.should eq("one\n\ntwo")
  end

  it "starts a new stream without a separator" do
    ResponsesSpec.with_server("", content_type: "text/event-stream") do |base, _requests|
      protocol = ResponsesSpec.protocol(ResponsesSpec.openai(base))
      protocol.build_chunk(j(%({"type": "response.reasoning_summary_part.added", "output_index": 3,
                                "summary_index": 0})).as_h)

      expect_raises(CrystalLLM::Error, /no stream events/) do
        protocol.stream_response(CrystalLLM::Protocol::Payload.new) { }
      end
      chunk = protocol.build_chunk(j(%({"type": "response.reasoning_summary_part.added", "output_index": 0,
                                        "summary_index": 0})).as_h)

      chunk.thinking.should be_nil
    end
  end

  it "accumulates a function call across item and argument events" do
    message = accumulate([
      %({"type": "response.output_item.added", "output_index": 1,
         "item": {"type": "function_call", "call_id": "call_1", "name": "weather"}}),
      {type: "response.function_call_arguments.delta", output_index: 1, delta: %({"city":)}.to_json,
      {type: "response.function_call_arguments.delta", output_index: 1, delta: %("Berlin"})}.to_json,
    ])

    message.tool_calls.keys.should eq(["call_1"])
    message.tool_calls["call_1"].not_nil!.name.should eq("weather")
    message.tool_calls["call_1"].not_nil!.arguments.should eq(j(%({"city": "Berlin"})).as_h)
  end

  it "takes a function call's arguments from its completed item" do
    message = accumulate([
      %({"type": "response.output_item.added", "output_index": 1, "item": #{FUNCTION_ITEM}}),
      {type: "response.function_call_arguments.delta", output_index: 1, delta: %({"city":)}.to_json,
      %({"type": "response.output_item.done", "output_index": 1,
         "item": #{function_item(%({"arguments": "{\\"city\\":\\"Berlin\\"}"}))}}),
    ])

    message.tool_calls.keys.should eq(["call_1"])
    message.tool_calls["call_1"].not_nil!.name.should eq("weather")
    message.tool_calls["call_1"].not_nil!.arguments.should eq(j(%({"city": "Berlin"})).as_h)
  end

  it "keeps the joined arguments when every delta arrived before the completed item" do
    message = accumulate([
      %({"type": "response.output_item.added", "output_index": 0, "item": #{FUNCTION_ITEM}}),
      {type: "response.function_call_arguments.delta", output_index: 0, delta: %({"city":"Berlin"})}.to_json,
      %({"type": "response.output_item.done", "output_index": 0,
         "item": #{function_item(%({"arguments": "{\\"city\\":\\"Berlin\\"}"}))}}),
    ])

    message.tool_calls["call_1"].not_nil!.arguments.should eq(j(%({"city": "Berlin"})).as_h)
  end

  it "reports a function call the output limit cut off as truncated" do
    events = [
      %({"type": "response.output_item.added", "output_index": 0, "item": #{FUNCTION_ITEM}}),
      {type: "response.function_call_arguments.delta", output_index: 0, delta: %({"city":)}.to_json,
      %({"type": "response.output_item.done", "output_index": 0,
         "item": #{function_item(%({"arguments": "{\\"city\\":", "status": "incomplete"}))}}),
      INCOMPLETE,
    ]

    expect_raises(CrystalLLM::ToolCallTruncatedError) { accumulate(events) }
  end

  it "reports a function call cut off before any arguments as truncated" do
    events = [
      %({"type": "response.output_item.added", "output_index": 0, "item": #{FUNCTION_ITEM}}),
      %({"type": "response.output_item.done", "output_index": 0,
         "item": #{function_item(%({"status": "incomplete"}))}}),
      INCOMPLETE,
    ]

    expect_raises(CrystalLLM::ToolCallTruncatedError) { accumulate(events) }
  end

  it "captures encrypted reasoning from completed items" do
    chunk = build_chunk(%({"type": "response.output_item.done",
                           "item": {"type": "reasoning", "encrypted_content": "ENCRYPTED"}}))

    chunk.thinking.not_nil!.signature.should eq("ENCRYPTED")
    build_chunk(%({"type": "response.output_item.done", "item": {"type": "reasoning"}})).thinking.should be_nil
    build_chunk(%({"type": "response.output_item.done", "item": {"type": "message"}})).thinking.should be_nil
  end

  it "reads usage and model from the completed event" do
    chunk = build_chunk(%({"type": "response.completed", "response": {"model": "gpt-5.6-luna",
      "status": "completed", "usage": {"input_tokens": 10, "output_tokens": 7,
      "input_tokens_details": {"cached_tokens": 4}, "output_tokens_details": {"reasoning_tokens": 3}}}}))

    chunk.model.should eq("gpt-5.6-luna")
    chunk.tokens.input.should eq(6)
    chunk.tokens.output.should eq(7)
    chunk.tokens.cache_read.should eq(4)
    chunk.tokens.thinking.should eq(3)
    chunk.finish_reason.should eq("stop")
  end

  it "counts the web searches the completed event reports in tool_usage" do
    chunk = build_chunk(%({"type": "response.completed", "response": {"model": "gpt-5.2", "status": "completed",
      "usage": {"input_tokens": 8610, "output_tokens": 89}, "tool_usage": {"web_search": {"num_requests": 1}}}}))

    chunk.tokens.server_tool_use.should eq({"web_search_requests" => 1})
  end

  it "reads the server tool steps and the content filters of the completed event" do
    chunk = build_chunk(%({"type": "response.completed", "response": {"status": "completed", "output": [
      {"type": "web_search_call", "id": "ws_1", "action": {"type": "search", "sources": [{"url": "https://a.example"}]}}],
      "content_filters": [{"source_type": "completion",
                           "content_filter_results": {"violence": {"filtered": false, "severity": "safe"}}}]}}))

    chunk.server_tool_calls.map(&.id).should eq(["ws_1"])
    chunk.raw_content.not_nil!.as_a.size.should eq(1)
    chunk.content_filters.map(&.category).should eq(["violence"])
  end

  it "reads usage from a completed event that arrives split across reads" do
    completed = %({"type":"response.completed","response":{"model":"gpt-5.6-luna","status":"completed",) +
                %("error":null,"usage":{"input_tokens":10,"output_tokens":7}}})
    event = "event: response.completed\ndata: #{completed}\n\n"
    split = event.index!(%({"model"))
    handler = ->(context : HTTP::Server::Context, _count : Int32) do
      context.response.content_type = "text/event-stream"
      context.response.print(event[0...split])
      context.response.flush
      sleep 20.milliseconds
      context.response.print(event[split..])
    end
    TransportSpec.with_server(handler) do |base, _requests|
      chunks = [] of CrystalLLM::Chunk
      ResponsesSpec.protocol(ResponsesSpec.openai("#{base}/v1"))
        .stream_response(CrystalLLM::Protocol::Payload.new) { |chunk| chunks << chunk }

      chunks.map(&.tokens.output).should eq([7])
    end
  end

  it "reports a tool-call stop on the completed chunk of a function-call response" do
    chunk = build_chunk(%({"type": "response.completed", "response": {"model": "gpt-5.6-luna",
      "status": "completed", "output": [{"type": "function_call", "call_id": "call_1", "name": "weather",
                                         "arguments": "{}"}]}}))

    chunk.finish_reason.should eq("tool_calls")
    chunk.tool_call_stop?.should be_true
    chunk.stopped?.should be_false
    chunk.tool_calls.should be_empty
  end

  it "reports a normal stop when the provider ran every tool itself" do
    chunk = build_chunk(%({"type": "response.completed", "response": {"model": "gpt-5.6-luna",
      "status": "completed", "output": [{"type": "web_search_call", "id": "ws_1", "status": "completed"},
        {"type": "message", "content": [{"type": "output_text", "text": "Done"}]}]}}))

    chunk.finish_reason.should eq("stop")
    chunk.stopped?.should be_true
  end

  describe "#parse_streaming_error" do
    it "classifies a rate limit reported by a flat error event" do
      status, message = streaming_error({type: "error", code: "rate_limit_exceeded", message: "Slow down",
                                         param: nil, sequence_number: 3})

      status.should eq(429)
      message.should eq("Slow down")
    end

    it "classifies a server error reported by a flat error event" do
      streaming_error({type: "error", code: "server_error", message: "Internal error"})[0].should eq(500)
    end

    it "classifies an invalid API key reported by a flat error event" do
      streaming_error({type: "error", code: "invalid_api_key", message: "Invalid API key"})[0].should eq(401)
    end

    it "classifies an overloaded or unavailable service as a server-side failure" do
      statuses = %w[overloaded_error service_unavailable].map do |type|
        streaming_error({error: {type: type, message: "Try again later"}})[0]
      end

      statuses.should eq([529, 503])
    end

    it "falls back to a 400 for other flat error codes" do
      status, message = streaming_error({type: "error", code: "invalid_prompt", message: "Bad prompt"})

      status.should eq(400)
      message.should eq("Bad prompt")
    end

    it "still classifies nested error objects" do
      status, message = streaming_error({error: {type: "rate_limit_exceeded", message: "Slow down"}})

      status.should eq(429)
      message.should eq("Slow down")
    end

    it "classifies an error event that nests its code under an error object" do
      status, message = streaming_error({type: "error", error: {type: "too_many_requests",
                                                                code: "rate_limit_exceeded", message: "Slow down"}})

      status.should eq(429)
      message.should eq("Slow down")
    end

    it "classifies a nested error by its type when it carries no code" do
      streaming_error({type: "error", error: {type: "too_many_requests", message: "Slow down"}})[0].should eq(429)
    end

    it "leaves an event that reports no error to the Chat Completions reading" do
      streaming_error({message: "Something broke"}).should eq({nil, ""})
      streaming_error("Something broke").should eq({nil, "Something broke"})
    end
  end

  describe "stream errors" do
    nested_error_event = "event: error\ndata: " +
                         %({"type":"error","error":{"type":"too_many_requests","code":"rate_limit_exceeded",) +
                         %("headers":{"x-ms-fe-error":"true"},"message":"Your requests have exceeded token ) +
                         %(rate limit.","param":null},"sequence_number":1}\n\n)
    failed_response_event = "event: response.failed\ndata: " +
                            %({"type":"response.failed","response":{"object":"response","status":"failed",) +
                            %("error":{"code":"rate_limit_exceeded","message":"Your requests have exceeded ) +
                            %(token rate limit."},"model":"gpt-6-luna","output":[]},"sequence_number":2}\n\n)

    stream = ->(events : String) do
      ResponsesSpec.with_server(events, content_type: "text/event-stream") do |base, _requests|
        ResponsesSpec.protocol(ResponsesSpec.openai(base)).complete([ResponsesSpec.user("Hello")],
          tools: ResponsesSpec.tools, temperature: nil, on_chunk: ->(_chunk : CrystalLLM::Chunk) { nil })
      end
    end

    it "raises a rate limit that a service reports in a nested error event" do
      expect_raises(CrystalLLM::RateLimitError, /exceeded token rate limit/) do
        stream.call(nested_error_event + failed_response_event)
      end
    end

    it "raises a rate limit that a failed response reports" do
      expect_raises(CrystalLLM::RateLimitError, /exceeded token rate limit/) do
        stream.call(failed_response_event)
      end
    end

    it "raises a rate limit that OpenAI reports in a flat error event" do
      event = "event: error\ndata: " +
              %({"type":"error","code":"rate_limit_exceeded","message":"Rate limit reached for requests",) +
              %("param":null,"sequence_number":1}\n\n)

      expect_raises(CrystalLLM::RateLimitError, "Rate limit reached for requests") { stream.call(event) }
    end
  end

  it "preserves incomplete_details reason on completed events" do
    chunk = build_chunk(%({"type": "response.completed", "response": {"model": "gpt-5.6-luna",
      "status": "incomplete", "incomplete_details": {"reason": "max_output_tokens"}}}))

    chunk.finish_reason.should eq("max_tokens")
  end

  it "streams a whole request and assembles the answer" do
    events = [
      %({"type": "response.output_item.added", "output_index": 0, "item": {"type": "message"}}),
      text_part_added(0), text_delta(0, "Hel"), text_delta(0, "lo"),
      %({"type": "response.completed", "response": {"model": "gpt-5.6-luna", "status": "completed",
         "usage": {"input_tokens": 5, "output_tokens": 2},
         "output": [{"type": "message", "content": [{"type": "output_text", "text": "Hello"}]}]}}),
    ]
    ResponsesSpec.with_server(ResponsesSpec.sse(events), content_type: "text/event-stream") do |base, requests|
      chunks = [] of String?
      message = ResponsesSpec.protocol(ResponsesSpec.openai(base)).complete([ResponsesSpec.user("hi")],
        tools: ResponsesSpec.tools, temperature: nil,
        on_chunk: ->(chunk : CrystalLLM::Chunk) { chunks << chunk.content; nil })

      j(requests.first.body)["stream"].should eq(true)
      requests.first.resource.should eq("/v1/responses")
      chunks.compact.should eq(%w[Hel lo])
      message.content.should eq("Hello")
      message.model.should eq("gpt-5.6-luna")
      message.tokens.input.should eq(5)
      message.finish_reason.should eq("stop")
    end
  end
end
