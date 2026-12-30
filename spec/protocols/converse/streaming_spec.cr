# ported from spec/ruby_llm/protocols/converse/streaming_spec.rb and
# spec/ruby_llm/protocols/converse/chat_thinking_replay_spec.rb @ ruby_llm 2.3.0
#
# ruby_llm calls the private decoding helpers directly; here the frames go
# through `stream_response` from a local server, built with the framing of
# `BedrockSpec.frame`.
#
# Not ported: the examples of `json_error_body?`, ruby_llm's guess at what a
# body holds on Faraday 1, which reports no status while it streams. The
# status is always known here.
require "../../spec_helper"
require "../../support/bedrock_provider"

private def j(text : String) : JSON::Any
  BedrockSpec.j(text)
end

private def h(text : String) : CrystalLLM::Protocol::Payload
  BedrockSpec.h(text)
end

private def streaming : CrystalLLM::Protocols::Converse
  BedrockSpec.converse(BedrockSpec.model("bedrock-test-model"))
end

private def accumulate(protocol, events : Array(String)) : CrystalLLM::Message
  accumulator = CrystalLLM::Protocol::StreamAccumulator.new
  events.each { |event| accumulator.add(protocol.build_chunk(h(event))) }
  accumulator.to_message(nil)
end

# Streams *body* from a local server and returns the message, the chunks,
# and the requests the server received.
private def stream(body : Bytes, status : Int32 = 200,
                   model : CrystalLLM::Model = BedrockSpec.model("amazon.nova-2-lite-v1:0")) : {CrystalLLM::Message, Array(CrystalLLM::Chunk), Array(TransportSpec::Request)}
  result = nil
  BedrockSpec.with_server(BedrockSpec.stream_handler(body, status)) do |base, requests|
    protocol = BedrockSpec.converse(model, BedrockSpec.provider(BedrockSpec.config(base, max_retries: 0)))
    chunks = [] of CrystalLLM::Chunk
    message = protocol.stream_response(h(%({"messages": []}))) { |chunk| chunks << chunk }
    result = {message, chunks, requests}
  end
  result.not_nil!
end

# Converse with the check of a chunk that is no event stream callable.
private class StreamingSpecProtocol < CrystalLLM::Protocols::Converse
  def error_chunk(text : String) : Nil
    handle_non_eventstream_error_chunk(text.to_slice)
  end
end

private CITATION = %({"title": "facts.txt", "sourceContent": [{"text": "Matz created Ruby in 1995"}],
  "location": {"documentChar": {"documentIndex": 0, "start": 0, "end": 25}}})

private CITATION_EVENTS = [
  %({"contentBlockIndex": 0, "delta": {"citation": #{CITATION}}}),
  %({"contentBlockIndex": 0, "delta": {"text": "Matz made "}}),
  %({"contentBlockIndex": 0, "delta": {"text": "Ruby."}}),
  %({"contentBlockIndex": 0}),
  %({"contentBlockIndex": 1, "delta": {"text": " "}}),
  %({"contentBlockIndex": 1}),
  %({"contentBlockIndex": 2, "delta": {"citation": #{CITATION}}}),
  %({"contentBlockIndex": 2, "delta": {"text": "It dates from 1995."}}),
  %({"contentBlockIndex": 2}),
  %({"stopReason": "end_turn"}),
]

describe CrystalLLM::Protocols::Converse::Streaming do
  it "rejects different content blocks that reuse a tool call ID" do
    protocol = streaming
    expect_raises(CrystalLLM::Error, /Duplicate tool call ID in one response/) do
      accumulate(protocol, (0..1).map { |index|
        %({"contentBlockIndex": #{index}, "start": {"toolUse": {"toolUseId": "call_1", "name": "weather"}}})
      })
    end
  end

  it "matches interleaved tool arguments to their content blocks" do
    events = (0..1).map do |index|
      %({"contentBlockStart": {"contentBlockIndex": #{index}, "start": {"toolUse": {"toolUseId": "call_#{index}", "name": "weather"}}}})
    end
    %w[Paris London].each_with_index do |city, index|
      events << {contentBlockDelta: {contentBlockIndex: index, delta: {toolUse: {input: {city: city}.to_json}}}}.to_json
    end
    calls = accumulate(streaming, events).tool_calls

    calls["call_0"].not_nil!.arguments.should eq({"city" => JSON::Any.new("Paris")})
    calls["call_1"].not_nil!.arguments.should eq({"city" => JSON::Any.new("London")})
  end

  it "extracts thinking text and signatures from reasoningContent deltas" do
    text = streaming.build_chunk(h(%({"contentBlockDelta": {"delta": {"reasoningContent": {"text": "thinking text"}}}})))
    text.thinking.not_nil!.text.should eq("thinking text")

    signed = streaming.build_chunk(h(%({"contentBlockDelta": {"delta": {"reasoningContent": {"signature": "thinking-signature"}}}})))
    signed.thinking.not_nil!.text.should eq("")
    signed.thinking.not_nil!.signature.should eq("thinking-signature")
  end

  it "appends streamed reasoning text to its block" do
    stream = CrystalLLM::Protocols::Converse::ThinkingStream.new
    stream.add(h(%({"contentBlockDelta": {"contentBlockIndex": 0, "delta": {"reasoningContent": {"text": "Let"}}}})))
    stream.add(h(%({"contentBlockDelta": {"contentBlockIndex": 0, "delta": {"reasoningContent": {"text": " me think"}}}})))

    stream.raw_reasoning.not_nil!.dig("converse", 0, "reasoningContent", "reasoningText", "text").should eq("Let me think")
  end

  describe "citations" do
    it "streams a citation once the text it supports is complete" do
      protocol = streaming
      chunks = CITATION_EVENTS.first(4).map { |event| protocol.build_chunk(h(event)) }

      chunks.first(3).flat_map(&.citations).should be_empty
      chunks.last.citations.map(&.to_h).should eq([{"title" => JSON::Any.new("facts.txt"),
                                                    "cited_text" => JSON::Any.new("Matz created Ruby in 1995"), "start_index" => JSON::Any.new(0_i64),
                                                    "end_index" => JSON::Any.new(15_i64), "source_index" => JSON::Any.new(0_i64)}])
    end

    it "gives streamed citations the spans of the complete response" do
      complete = streaming.parse_completion_body(j(%({"stopReason": "end_turn", "usage": {}, "output": {"message": {"content": [
        {"citationsContent": {"content": [{"text": "Matz made Ruby."}], "citations": [#{CITATION}]}},
        {"text": " "},
        {"citationsContent": {"content": [{"text": "It dates from 1995."}], "citations": [#{CITATION}]}}]}}})), raw: nil).not_nil!
      streamed = accumulate(streaming, CITATION_EVENTS)

      streamed.citations.map(&.text).should eq(["Matz made Ruby.", "It dates from 1995."])
      streamed.citations.map(&.to_h).should eq(complete.citations.map(&.to_h))
    end

    it "streams the citations of a block left open when the message stops" do
      protocol = streaming
      pending = protocol.build_chunk(h(%({"contentBlockIndex": 3, "delta": {"citation": {"location": {"web":
        {"url": "https://ruby-lang.org", "domain": "ruby-lang.org"}}}}})))
      stopped = protocol.build_chunk(h(%({"stopReason": "end_turn"})))

      pending.citations.should be_empty
      stopped.citations.map(&.to_h).should eq([{"url" => JSON::Any.new("https://ruby-lang.org")}])
    end
  end

  it "reports server tool starts without treating them as function calls" do
    protocol = streaming
    start = protocol.build_chunk(h(%({"contentBlockIndex": 0, "start": {"toolUse": {"name": "nova_grounding",
      "toolUseId": "tooluse_1", "type": "server_tool_use"}}})))
    delta = protocol.build_chunk(h(%({"contentBlockIndex": 0, "delta": {"toolUse": {"input": "{\\"query\\":\\"ruby\\"}"}}})))
    result = protocol.build_chunk(h(%({"contentBlockIndex": 1, "start": {"toolResult": {"status": "success",
      "toolUseId": "tooluse_1", "type": "nova_grounding_result"}}})))

    start.tool_calls.should be_empty
    start.server_tool_calls.map(&.type).should eq(["server_tool_use"])
    start.server_tool_calls.first.name.should eq("nova_grounding")
    delta.tool_calls.should be_empty
    result.server_tool_calls.map(&.type).should eq(["nova_grounding_result"])
  end

  it "keeps redacted thinking distinct from omitted thinking" do
    chunk = streaming.build_chunk(h(%({"contentBlockDelta": {"delta": {"reasoningContent": {"redactedContent": "redacted-thinking"}}}})))

    chunk.thinking.not_nil!.text.should be_nil
    chunk.thinking.not_nil!.signature.should eq("redacted-thinking")
  end

  it "normalizes stopReason from messageStop events, and reads thinking tokens from usage details" do
    streaming.build_chunk(h(%({"messageStop": {"stopReason": "max_tokens"}}))).finish_reason.should eq("max_tokens")
    streaming.build_chunk(h(%({"metadata": {"usage": {"inputTokens": 10, "outputTokens": 5,
      "outputTokensDetails": {"reasoningTokens": 7}}}}))).tokens.thinking.should eq(7)
  end

  it "accumulates thinking deltas into the final message, keeping omitted thinking" do
    message = accumulate(streaming, [
      %({"contentBlockDelta": {"delta": {"reasoningContent": {"text": "thinking text"}}}}),
      %({"contentBlockDelta": {"delta": {"reasoningContent": {"signature": "thinking-signature"}}}}),
    ])
    message.thinking.not_nil!.text.should eq("thinking text")
    message.thinking.not_nil!.signature.should eq("thinking-signature")

    omitted = accumulate(streaming, [%({"contentBlockDelta": {"delta": {"reasoningContent": {"signature": "s"}}}})])
    omitted.thinking.not_nil!.text.should eq("")
  end

  it "escapes the model id into the converse-stream path" do
    streaming.stream_url.should eq("/model/bedrock-test-model/converse-stream")
  end

  describe "error events" do
    it "raises the mapped error for each Bedrock exception frame" do
      {
        "throttlingException"         => CrystalLLM::RateLimitError,
        "validationException"         => CrystalLLM::BadRequestError,
        "accessDeniedException"       => CrystalLLM::UnauthorizedError,
        "unrecognizedClientException" => CrystalLLM::UnauthorizedError,
        "serviceUnavailableException" => CrystalLLM::ServiceUnavailableError,
        "internalServerException"     => CrystalLLM::ServerError,
      }.each do |key, error_class|
        error = expect_raises(CrystalLLM::Error, /nope/) { streaming.build_chunk(h({key => {message: "nope"}}.to_json)) }
        error.class.should eq(error_class)
      end
    end

    it "falls back to the exception name, or a default message for a typed error event" do
      expect_raises(CrystalLLM::BadRequestError, /validationException/) { streaming.build_chunk(h(%({"validationException": {}}))) }
      expect_raises(CrystalLLM::ServerError, /stream broke/) do
        streaming.build_chunk(h(%({"type": "error", "error": {"message": "stream broke"}})))
      end
      expect_raises(CrystalLLM::ServerError, /Bedrock streaming error/) { streaming.build_chunk(h(%({"type": "error"}))) }
    end
  end

  describe "stream_response" do
    it "decodes ConverseStream frames into chunks and the assembled message" do
      body = BedrockSpec.join(
        BedrockSpec.event("messageStart", {role: "assistant"}),
        BedrockSpec.event("contentBlockDelta", {contentBlockIndex: 0, delta: {text: "Hel"}}),
        BedrockSpec.event("contentBlockDelta", {contentBlockIndex: 0, delta: {text: "lo"}}),
        BedrockSpec.event("contentBlockStop", {contentBlockIndex: 0}),
        BedrockSpec.event("messageStop", {stopReason: "end_turn"}),
        BedrockSpec.event("metadata", {usage: {inputTokens: 3, outputTokens: 2, cacheReadInputTokens: 1}}))
      message, chunks, requests = stream(body)

      chunks.compact_map(&.content).join.should eq("Hello")
      message.content.should eq("Hello")
      message.finish_reason.should eq("stop")
      message.tokens.input.should eq(3)
      message.tokens.cache_read.should eq(1)
      message.model.should eq("amazon.nova-2-lite-v1:0")
      requests.first.headers["Accept"].should eq("application/vnd.amazon.eventstream")
      requests.first.body.should eq(%({"messages":[]}))
    end

    it "decodes a frame split across reads" do
      frame = BedrockSpec.join(BedrockSpec.event("contentBlockDelta", {contentBlockIndex: 0, delta: {text: "Hi"}}),
        BedrockSpec.event("messageStop", {stopReason: "end_turn"}))
      # The first split leaves the zero bytes of a frame's length on their own.
      [3, 7, 20].each do |split|
        handler = ->(context : HTTP::Server::Context, _index : Int32) do
          context.response.content_type = "application/vnd.amazon.eventstream"
          context.response.write(frame[0, split])
          context.response.flush
          sleep 5.milliseconds
          context.response.write(frame[split, frame.size - split])
          nil
        end
        BedrockSpec.with_server(handler) do |base, _requests|
          protocol = BedrockSpec.converse(BedrockSpec.model, BedrockSpec.provider(BedrockSpec.config(base)))
          protocol.stream_response(h("{}")) { }.content.should eq("Hi")
        end
      end
    end

    it "logs the event keys when stream debugging is on" do
      CrystalLLM.config.log_stream_debug = true
      log = capture_log { stream(BedrockSpec.event("messageStop", {stopReason: "end_turn"})) }

      # The word "key" is the API key of the spec's configuration, so it is redacted.
      log.should contain("Bedrock stream event [FILTERED]s: [\"stopReason\"]")
    end

    it "raises an exception frame under its exception type, keeping an unparseable payload as its message" do
      body = BedrockSpec.join(BedrockSpec.event("contentBlockDelta", {contentBlockIndex: 0, delta: {text: "Hi"}}),
        BedrockSpec.exception("throttlingException", "Too many requests"))
      expect_raises(CrystalLLM::RateLimitError, /Too many requests/) { stream(body) }

      expect_raises(CrystalLLM::BadRequestError, /bad input/) do
        stream(BedrockSpec.exception("validationException", %({"message": "bad input"})))
      end
    end

    it "rewraps an error frame under its code and message headers, and still raises for one naming nothing" do
      coded = BedrockSpec.frame({":message-type" => "error", ":error-code" => "InternalFailure",
                                 ":error-message" => "it broke"}, "")
      expect_raises(CrystalLLM::ServerError, /InternalFailure: it broke/) { stream(coded) }

      bare = BedrockSpec.frame({":message-type" => "error"}, "")
      expect_raises(CrystalLLM::ServerError, /Bedrock streaming error/) { stream(bare) }
    end

    it "unwraps a base64 bytes envelope and skips an undecodable payload" do
      body = BedrockSpec.join(
        BedrockSpec.frame({":message-type" => "event"}, "not json"),
        BedrockSpec.frame({":message-type" => "event"},
          {bytes: Base64.strict_encode({contentBlockIndex: 0, delta: {text: "inside"}}.to_json)}.to_json),
        BedrockSpec.event("messageStop", {stopReason: "end_turn"}))
      message, _chunks, _requests = stream(body)

      message.content.should eq("inside")
    end

    it "raises the message of a JSON error body that is not an event stream" do
      expect_raises(CrystalLLM::Error, /security token included in the request is expired/) do
        stream(%({"message":"The security token included in the request is expired"}).to_slice)
      end
      expect_raises(CrystalLLM::Error, /stream broke/) { stream(%({"error":"stream broke"}).to_slice) }
      expect_raises(CrystalLLM::Error, /Bedrock streaming error/) { stream(%(["stream", "broke", "as", "a", "list"]).to_slice) }
    end

    it "raises on an SSE error frame" do
      expect_raises(CrystalLLM::Error, /sse broke/) do
        stream("event: error\ndata: {\"message\":\"sse broke\"}\n\n".to_slice)
      end
    end

    it "ignores an SSE error frame with no data line, and an error frame that is not valid JSON" do
      protocol = StreamingSpecProtocol.new(BedrockSpec.provider, BedrockSpec.model)

      ["event: error\n\n", %({"error": broken), "\u0000\u0001event"].each { |chunk| protocol.error_chunk(chunk).should be_nil }
      expect_raises(CrystalLLM::ServerError, /stream broke/) { protocol.error_chunk(%({"error":{"message":"stream broke"}})) }
    end

    it "raises a CrystalLLM error for bytes it cannot read" do
      expect_raises(CrystalLLM::Error, "Bedrock returned an unreadable event stream") do
        stream("not json and not an event stream".to_slice)
      end
    end

    it "raises the parsed error of a failed response" do
      expect_raises(CrystalLLM::BadRequestError, /bad model/) do
        stream(%({"message": "bad model"}).to_slice, status: 400)
      end
      expect_raises(CrystalLLM::ForbiddenError) { stream("not json".to_slice, status: 403) }
    end

    it "raises the parsed error when the body of a failed response arrives across two reads" do
      handler = ->(context : HTTP::Server::Context, _index : Int32) do
        context.response.status_code = 403
        context.response.content_type = "application/json"
        context.response.print(%({"message":"The secu))
        context.response.flush
        sleep 5.milliseconds
        context.response.print(%(rity token is invalid."}))
        nil
      end
      BedrockSpec.with_server(handler) do |base, _requests|
        protocol = BedrockSpec.converse(BedrockSpec.model, BedrockSpec.provider(BedrockSpec.config(base, max_retries: 0)))
        expect_raises(CrystalLLM::ForbiddenError, /The security token is invalid/) { protocol.stream_response(h("{}")) { } }
      end
    end

    it "retries a stream that delivered nothing, decoding the retry from a fresh decoder" do
      frame = BedrockSpec.join(BedrockSpec.event("contentBlockDelta", {contentBlockIndex: 0, delta: {text: "Hi"}}),
        BedrockSpec.event("messageStop", {stopReason: "end_turn"}))
      handler = ->(context : HTTP::Server::Context, index : Int32) do
        if index == 1
          TransportSpec.json(context, 503, %({"message": "busy"}))
        else
          context.response.content_type = "application/vnd.amazon.eventstream"
          context.response.write(frame)
        end
        nil
      end
      BedrockSpec.with_server(handler) do |base, requests|
        protocol = BedrockSpec.converse(BedrockSpec.model, BedrockSpec.provider(BedrockSpec.config(base)))
        protocol.stream_response(h("{}")) { }.content.should eq("Hi")
        requests.size.should eq(2)
      end
    end

    it "decodes a retry without the bytes of a frame the dropped attempt left unfinished" do
      frames = BedrockSpec.join(BedrockSpec.event("contentBlockDelta", {contentBlockIndex: 0, delta: {text: "Hello"}}),
        BedrockSpec.event("messageStop", {stopReason: "end_turn"}))
      handler = ->(context : HTTP::Server::Context, index : Int32) do
        context.response.content_type = "application/vnd.amazon.eventstream"
        if index == 1
          context.response.write(frames[0, 7])
          context.response.flush
          context.response.upgrade(&.close)
        else
          context.response.write(frames)
        end
        nil
      end
      BedrockSpec.with_server(handler) do |base, requests|
        protocol = BedrockSpec.converse(BedrockSpec.model, BedrockSpec.provider(BedrockSpec.config(base)))
        protocol.stream_response(h("{}")) { }.content.should eq("Hello")
        requests.size.should eq(2)
      end
    end

    it "retries a stream whose first frame is an error, since nothing was delivered" do
      handler = ->(context : HTTP::Server::Context, index : Int32) do
        context.response.content_type = "application/vnd.amazon.eventstream"
        context.response.write(index == 1 ? BedrockSpec.exception("throttlingException", %({"message": "slow down"})) : BedrockSpec.event("messageStop", {stopReason: "end_turn"}))
        nil
      end
      BedrockSpec.with_server(handler) do |base, requests|
        protocol = BedrockSpec.converse(BedrockSpec.model, BedrockSpec.provider(BedrockSpec.config(base)))
        protocol.stream_response(h("{}")) { }.finish_reason.should eq("stop")
        requests.size.should eq(2)
      end
    end

    it "fails a stream whose deltas are followed by an error frame, without retrying it" do
      body = BedrockSpec.join(BedrockSpec.event("contentBlockDelta", {contentBlockIndex: 0, delta: {text: "Hi"}}),
        BedrockSpec.exception("serviceUnavailableException", "gone"))
      BedrockSpec.with_server(BedrockSpec.stream_handler(body)) do |base, requests|
        protocol = BedrockSpec.converse(BedrockSpec.model, BedrockSpec.provider(BedrockSpec.config(base)))
        chunks = [] of String
        expect_raises(CrystalLLM::ServiceUnavailableError, /gone/) do
          protocol.stream_response(h("{}")) { |chunk| chunks << chunk.content.to_s }
        end
        chunks.should eq(["Hi"])
        requests.size.should eq(1)
      end
    end
  end

  describe "a stream that closes early" do
    text = BedrockSpec.event("contentBlockDelta", {contentBlockIndex: 0, delta: {text: "Hel"}})

    it "raises when the stream closes before messageStop" do
      expect_raises(CrystalLLM::ConnectionError, "Provider stream ended before completion") { stream(text) }
    end

    it "checks each stream on its own" do
      whole = BedrockSpec.join(text, BedrockSpec.event("messageStop", {stopReason: "end_turn"}))
      handler = ->(context : HTTP::Server::Context, index : Int32) do
        context.response.content_type = "application/vnd.amazon.eventstream"
        context.response.write(index == 1 ? whole : text)
        nil
      end
      BedrockSpec.with_server(handler) do |base, _requests|
        protocol = BedrockSpec.converse(BedrockSpec.model, BedrockSpec.provider(BedrockSpec.config(base, max_retries: 0)))
        protocol.stream_response(h("{}")) { }.content.should eq("Hel")

        expect_raises(CrystalLLM::ConnectionError, "Provider stream ended before completion") do
          protocol.stream_response(h("{}")) { }
        end
      end
    end

    it "raises the empty stream error for a stream with no events" do
      error = expect_raises(CrystalLLM::Error, "Provider returned no stream events") { stream(Bytes.empty) }

      error.class.should eq(CrystalLLM::Error)
    end
  end

  it "completes a server tool call with its streamed input when its block stops" do
    message = accumulate(streaming, [
      %({"contentBlockIndex": 0, "start": {"toolUse": {"name": "nova_code_interpreter", "toolUseId": "tooluse_1",
        "type": "server_tool_use"}}}),
      %({"contentBlockIndex": 0, "delta": {"toolUse": {"input": "{\\"snippet\\":"}}}),
      %({"contentBlockIndex": 0, "delta": {"toolUse": {"input": "\\"1+1\\"}"}}}),
      %({"contentBlockIndex": 0}),
    ])

    message.tool_calls.should be_empty
    message.server_tool_calls.map(&.input).should eq([j(%({"snippet": "1+1"}))])
  end

  describe "thinking signatures on content block starts" do
    it "reads the signature out of reasoningText, or falls back to redacted content" do
      streaming.build_chunk(h(%({"contentBlockStart": {"contentBlockIndex": 0, "start": {"reasoningContent":
        {"reasoningText": {"text": "t", "signature": "sig"}}}}}))).thinking.not_nil!.signature.should eq("sig")
      streaming.build_chunk(h(%({"contentBlockStart": {"contentBlockIndex": 0, "start": {"reasoningContent":
        {"redactedContent": "red"}}}}))).thinking.not_nil!.signature.should eq("red")
      streaming.build_chunk(h(%({"contentBlockStart": {"contentBlockIndex": 0, "start": {"reasoningContent": {}}}})))
        .thinking.should be_nil
    end
  end

  describe "tool call frames" do
    it "reads a tool call out of a content block start, and argument fragments out of a delta" do
      start = streaming.build_chunk(h(%({"contentBlockStart": {"contentBlockIndex": 2, "start": {"toolUse":
        {"toolUseId": "tool_1", "name": "weather"}}}})))
      call = start.tool_calls.first
      call.provider_call_id.should eq("tool_1")
      call.name.should eq("weather")

      delta = streaming.build_chunk(h(%({"contentBlockDelta": {"contentBlockIndex": 2, "delta": {"toolUse": {"input": "{\\"a\\""}}}})))
      delta.tool_calls.first.arguments_fragment.should eq(%({"a"))
      streaming.build_chunk(h(%({"contentBlockStart": {"contentBlockIndex": 0, "start": {}}}))).tool_calls.should be_empty
    end
  end

  describe "normalized deltas" do
    it "parses a JSON string delta, and treats an empty or unparseable one as no delta" do
      streaming.build_chunk(h(%({"delta": "{\\"text\\": \\"hi\\"}"}))).content.should eq("hi")
      streaming.build_chunk(h(%({"delta": ""}))).content.should be_nil
      streaming.build_chunk(h(%({"delta": "{nope"}))).content.should be_nil
    end
  end

  it "raises ToolCallTruncatedError when maxTokens cuts off a tool call" do
    expect_raises(CrystalLLM::ToolCallTruncatedError) do
      accumulate(streaming, [
        %({"contentBlockStart": {"contentBlockIndex": 0, "start": {"toolUse": {"toolUseId": "t1", "name": "weather"}}}}),
        %({"contentBlockDelta": {"contentBlockIndex": 0, "delta": {"toolUse": {"input": "{\\"city\\": \\"Par"}}}}),
        %({"messageStop": {"stopReason": "max_tokens"}}),
      ])
    end
  end

  describe "thinking replay" do
    signed = %({"reasoningContent": {"reasoningText": {"text": "first", "signature": "sig-1"}}})
    redacted = %({"reasoningContent": {"redactedContent": "cmVkYWN0ZWQ="}})

    it "replays every signed and redacted block in order" do
      protocol = streaming
      answer = protocol.parse_completion_body(j(%({"output": {"message": {"content": [#{signed}, #{redacted},
        {"text": "Answer"}]}}, "usage": {}})), raw: nil).not_nil!

      protocol.render_messages([answer]).first["content"].should eq(j(%([#{signed}, #{redacted}, {"text": "Answer"}])))
    end

    it "replays thinking assembled from multiple streamed blocks, joining encrypted fragments" do
      message = accumulate(streaming, [
        %({"messageStart": {"role": "assistant"}}),
        %({"contentBlockDelta": {"contentBlockIndex": 0, "delta": {"reasoningContent": {"text": "Let "}}}}),
        %({"contentBlockDelta": {"contentBlockIndex": 0, "delta": {"reasoningContent": {"text": "me think", "signature": "sig"}}}}),
        %({"contentBlockDelta": {"contentBlockIndex": 1, "delta": {"reasoningContent": {"redactedContent": "#{Base64.strict_encode("ab")}"}}}}),
        %({"contentBlockDelta": {"contentBlockIndex": 1, "delta": {"reasoningContent": {"redactedContent": "#{Base64.strict_encode("cd")}"}}}}),
        %({"contentBlockDelta": {"contentBlockIndex": 2, "delta": {"text": "Answer"}}}),
        %({"messageStop": {"stopReason": "end_turn"}}),
      ])

      streaming.render_messages([message]).first["content"].should eq(j(%([
        {"reasoningContent": {"reasoningText": {"text": "Let me think", "signature": "sig"}}},
        {"reasoningContent": {"redactedContent": "#{Base64.strict_encode("abcd")}"}},
        {"text": "Answer"}])))
    end

    it "preserves thinking supplied on a block start, and clears the previous stream's thinking" do
      protocol = streaming
      first = accumulate(protocol, [
        %({"contentBlockStart": {"contentBlockIndex": 0, "start": {"reasoningContent": {"reasoningText": {"text": "start", "signature": "s"}}}}}),
        %({"messageStop": {"stopReason": "end_turn"}}),
      ])
      first.raw_reasoning.not_nil!.dig("converse", 0, "reasoningContent", "reasoningText", "text").should eq("start")

      second = accumulate(protocol, [%({"messageStart": {"role": "assistant"}}),
                                     %({"contentBlockDelta": {"contentBlockIndex": 0, "delta": {"text": "plain"}}}),
                                     %({"messageStop": {"stopReason": "end_turn"}})])
      second.raw_reasoning.should be_nil
    end

    it "rebuilds the thinking Bedrock produced, and sends none whose producer is unknown" do
      thinking = CrystalLLM::Thinking.new(text: "Adding.", signature: "sig")
      entry = CrystalLLM::Accounting::Usage::Entry.new(operation: :chat, provider: "bedrock",
        model: "amazon.nova-2-lite-v1:0", status: :succeeded)
      ours = CrystalLLM::Message.new(role: "assistant", content: "Done.", thinking: thinking, usage_entries: [entry])
      unknown = CrystalLLM::Message.new(role: "assistant", content: "Done.", thinking: thinking)

      streaming.render_messages([ours]).first["content"].should eq(j(%([
        {"reasoningContent": {"reasoningText": {"text": "Adding.", "signature": "sig"}}}, {"text": "Done."}])))
      streaming.render_messages([unknown]).first["content"].should eq(j(%([{"text": "Done."}])))
    end

    it "does not replay another protocol's native thinking blocks, nor thinking whose producer is unknown" do
      anthropic = CrystalLLM::Message.new(role: "assistant", content: "Answer",
        raw_reasoning: j(%({"anthropic": [{"type": "thinking", "thinking": "x", "signature": "y"}]})),
        thinking: CrystalLLM::Thinking.new(text: "x", signature: "y"))

      streaming.render_messages([anthropic]).first["content"].should eq(j(%([{"text": "Answer"}])))
    end
  end
end
