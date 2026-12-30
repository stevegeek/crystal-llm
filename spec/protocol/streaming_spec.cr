# ported from spec/ruby_llm/protocol/streaming_spec.rb @ ruby_llm 2.3.0.

require "../spec_helper"
require "../support/fake_provider"
require "./streaming_support"

private alias Feed = StreamingSpec::Feed

private RATE_LIMIT = %({"error":{"message":"Rate limit exceeded"}})

private def parsed_error : JSON::Any
  JSON.parse(RATE_LIMIT)
end

# A logger that writes to *io*.
private def logger_to(io : IO) : Log
  Log.new("spec", Log::IOBackend.new(io, dispatcher: Log::DispatchMode::Sync), Log::Severity::Debug)
end

describe CrystalLLM::Protocol::Streaming do
  before_each { FakeLLM.register }

  describe "a streamed completion" do
    it "yields the chunks in order and assembles the message" do
      FakeLLM.with_server(FakeLLM.chunks("Hel", "lo", " there", input: 11, output: 7)) do |provider, requests|
        chunks = [] of CrystalLLM::Chunk

        message = StreamingSpec.complete(provider) { |chunk| chunks << chunk }

        chunks.map(&.content).should eq(["Hel", "lo", " there", nil])
        message.role.should eq("assistant")
        message.content.should eq("Hello there")
        message.tokens.input.should eq(11)
        message.tokens.output.should eq(7)
        message.finish_reason.should eq("stop")
        message.model_id.should eq("fake-1")
        requests.size.should eq(1)
        requests.first.resource.should eq("/v1/chat")
        JSON.parse(requests.first.body)["stream"].should eq(true)
      end
    end

    it "assembles tool calls from argument fragments keyed by their index" do
      reply = FakeLLM.stream(
        {model: "fake-1", tool_calls: [{index: 0, id: "call_1", name: "weather", arguments: ""}]},
        {tool_calls: [{index: 0, arguments: %({"city":)}]},
        {tool_calls: [{index: 1, id: "call_2", name: "time", arguments: %({"zone":"UTC"})}]},
        {tool_calls: [{index: 0, arguments: %("Paris"})}]},
        {usage: {input: 4, output: 9}, finish_reason: "tool_calls"})
      FakeLLM.with_server(reply) do |provider, _requests|
        message = StreamingSpec.complete(provider)

        message.tool_calls.keys.should eq(["call_1", "call_2"])
        message.tool_calls["call_1"].not_nil!.name.should eq("weather")
        message.tool_calls["call_1"].not_nil!.arguments.should eq({"city" => JSON::Any.new("Paris")})
        message.tool_calls["call_2"].not_nil!.name.should eq("time")
        message.tool_calls["call_2"].not_nil!.arguments.should eq({"zone" => JSON::Any.new("UTC")})
        message.finish_reason.should eq("tool_calls")
        message.tokens.output.should eq(9)
      end
    end

    it "reads a stream cut into reads of any size" do
      body = FakeLLM.chunks("Hel", "lo").body
      scripts = [StreamingSpec::Script.new(body.chars.each_slice(7).map(&.join).to_a)]
      StreamingSpec.with_scripted_server(scripts) do |provider, _count|
        chunks = [] of String?

        message = StreamingSpec.complete(provider) { |chunk| chunks << chunk.content }

        chunks.should eq(["Hel", "lo", nil])
        message.content.should eq("Hello")
      end
    end

    it "attaches one usage entry with the tokens the stream reported" do
      FakeLLM.with_server(FakeLLM.chunks("Hello", input: 10, output: 7)) do |provider, _requests|
        recorded = [] of CrystalLLM::Accounting::Usage::Entry
        recorder = ->(entry : CrystalLLM::Accounting::Usage::Entry) { recorded << entry; nil }

        message = StreamingSpec.complete(provider, usage_recorder: recorder)

        entries = message.crystal_llm_usage_entries
        entries.map(&.status).should eq(["succeeded"])
        entries.first.operation.should eq("chat")
        entries.first.tokens.input.should eq(10)
        entries.first.tokens.output.should eq(7)
        recorded.size.should eq(1)
        recorded.first.should be(entries.first)
      end
    end

    it "delivers the chunk a protocol held back, after the stream" do
      FakeLLM.with_server(FakeLLM.chunks("Hello")) do |provider, _requests|
        chunks = [] of String?
        protocol = StreamingSpecRemainderChat.new(provider, FakeLLM.model)

        message = protocol.complete(StreamingSpec.messages, tools: FakeLLM.tools, temperature: nil,
          on_chunk: ->(chunk : CrystalLLM::Chunk) { chunks << chunk.content; nil })

        chunks.should eq(["Hello", nil, " (held back)"])
        message.content.should eq("Hello (held back)")
      end
    end

    it "holds nothing back by default" do
      StreamingSpec.protocol.stream_remainder.should be_nil
    end

    it "sends additional headers without replacing the provider's" do
      FakeLLM.with_server(FakeLLM.chunks("Hello")) do |provider, requests|
        StreamingSpec.complete(provider, headers: {"X-Trace" => "abc", "Authorization" => "Bearer other"})

        requests.first.headers["X-Trace"].should eq("abc")
        requests.first.headers["Authorization"].should eq("Bearer fake-key")
      end
    end

    it "yields each parsed event of an event stream and returns the response" do
      FakeLLM.with_server(FakeLLM.stream({n: 1}, {n: 2})) do |provider, requests|
        events = [] of Int64

        response = StreamingSpecChat.new(provider, FakeLLM.model)
          .stream_events("events", {"q" => JSON::Any.new("x")}, {"X-Trace" => "abc"}) do |event|
            events << event["n"].as_i64
          end

        events.should eq([1, 2])
        response.status.should eq(200)
        requests.first.resource.should eq("/v1/events")
        requests.first.headers["X-Trace"].should eq("abc")
        JSON.parse(requests.first.body).should eq(JSON.parse(%({"q":"x"})))
      end
    end

    it "ignores the DONE sentinel, payloads that are not objects, and data that is not JSON" do
      reply = FakeLLM.stream_events(["true", "[1, 2]", %("text"), "{broken", %({"model":"fake-1","content":"ok"})])
      FakeLLM.with_server(reply) do |provider, _requests|
        chunks = [] of String?

        message = StreamingSpec.complete(provider) { |chunk| chunks << chunk.content }

        chunks.should eq(["ok"])
        message.content.should eq("ok")
      end
    end

    it "raises when the stream held no events" do
      FakeLLM.with_server(FakeLLM.stream_events([] of String)) do |provider, requests|
        error = expect_raises(CrystalLLM::Error, "Provider returned no stream events") do
          StreamingSpec.complete(provider) { |_chunk| raise "No chunks should be delivered" }
        end

        error.response.not_nil!.status.should eq(200)
        requests.size.should eq(1)
      end
    end

    it "reads a streamed 2xx other than 200 as a success" do
      reply = FakeLLM.stream({model: "fake-1", content: "hi", finish_reason: "stop"}, status: 201)
      FakeLLM.with_server(reply) do |provider, _requests|
        StreamingSpec.complete(provider).content.should eq("hi")
      end
    end
  end

  describe "the data handler" do
    it "skips non-hash SSE payloads" do
      feed = Feed.new

      feed.read("data: true\n\n")

      feed.events.should be_empty
    end

    it "does not count an unparsable or non-hash event as delivered" do
      progress = StreamingSpec::StreamProgress.new
      parser = CrystalLLM::Transport::EventStreamParser.new

      StreamingSpec.protocol.spec_handle_sse("data: not json\n\ndata: true\n\n".to_slice, parser,
        StreamingSpec.env, progress) { |_data| nil }

      progress.started?.should be_false
    end

    it "processes hash SSE payloads" do
      feed = Feed.new

      feed.read(%(data: {"content":"ok"}\n\n))

      feed.contents.should eq(["ok"])
    end

    it "delivers an SSE payload whose error is null" do
      feed = Feed.new

      feed.read(%(data: {"content":"ok","error":null}\n\n))

      feed.contents.should eq(["ok"])
    end

    it "routes a read with a 2xx status to the events" do
      feed = Feed.new

      feed.read(%(data: {"content":"ok"}\n\n), StreamingSpec.env(201))

      feed.contents.should eq(["ok"])
      feed.state.buffer.empty?.should be_true
    end

    it "routes a read with a failed status to the error body" do
      feed = Feed.new

      feed.read(%(data: {"content":"ok"}\n\n), StreamingSpec.env(403))

      feed.events.should be_empty
      feed.state.buffer_text.should eq(%(data: {"content":"ok"}\n\n))
    end

    it "marks stream progress only once a chunk is delivered" do
      feed = Feed.new

      expect_raises(CrystalLLM::ServerError) { feed.read("data: #{RATE_LIMIT}\n\n") }
      feed.progress.started?.should be_false

      feed.read(%(data: {"content":"ok"}\n\n))

      feed.progress.started?.should be_true
    end

    it "raises an error event that arrives split across reads" do
      feed = Feed.new

      feed.read(%(event: error\ndata: {"error":{"mes))

      expect_raises(CrystalLLM::ServerError, /Rate limit exceeded/) do
        feed.read(%(sage":"Rate limit exceeded"}}\n\n))
      end
    end

    it "delivers an event when a read starts inside its JSON" do
      feed = Feed.new

      feed.read(%(data: {"content":"ok","meta":))
      feed.read(%({"error":null}}\n\n))

      feed.contents.should eq(["ok"])
    end

    it "delivers an event when its data arrives in a read of its own" do
      feed = Feed.new

      feed.read("data: ")
      feed.read(%({"content":"ok","response":{"error":null}}\n\n))

      feed.contents.should eq(["ok"])
    end

    it "raises a bare JSON error body" do
      expect_raises(CrystalLLM::ServerError, /Rate limit exceeded/) { Feed.new.read("#{RATE_LIMIT}\n\n") }
    end

    it "raises a bare JSON error body that arrives split across reads" do
      feed = Feed.new

      feed.read(%({"error":{"message":))

      expect_raises(CrystalLLM::ServerError, /Rate limit exceeded/) { feed.read(%("Rate limit exceeded"}})) }
    end

    it "raises a bare JSON error body that follows a blank read" do
      feed = Feed.new

      feed.read("\n")
      feed.state.json_body.should be_nil

      expect_raises(CrystalLLM::ServerError, /Overloaded/) { feed.read(%({"error":{"message":"Overloaded"}})) }
    end

    it "ignores a bare JSON body without an error" do
      feed = Feed.new

      feed.read(%({"detail":"Service busy"}))

      feed.events.should be_empty
    end

    it "ignores a bare JSON body whose error is null" do
      feed = Feed.new

      feed.read(%({"status":"completed","error":null}))

      feed.events.should be_empty
    end

    it "ignores a bare JSON body that only mentions an error" do
      feed = Feed.new

      feed.read(%({"detail":{"error":"Service busy"}}))

      feed.events.should be_empty
    end

    it "rejects an oversized bare JSON body before retaining it" do
      feed = Feed.new

      expect_raises(CrystalLLM::Error, "Streaming JSON response exceeds #{StreamingSpec::LIMIT} bytes") do
        feed.read(%({"detail":"#{"x" * StreamingSpec::LIMIT}))
      end
      feed.state.buffer.empty?.should be_true
    end

    it "limits the accumulated JSON bytes across network reads" do
      feed = Feed.new
      feed.read(%({"detail":"))

      expect_raises(CrystalLLM::Error, /JSON response exceeds #{StreamingSpec::LIMIT} bytes/) do
        feed.read("é" * (StreamingSpec::LIMIT // 2))
      end
      feed.state.buffer_text.should eq(%({"detail":"))
    end

    it "stops retaining a failed response body past the limit, leaving its status to raise" do
      buffer = IO::Memory.new
      buffer << "<html>"

      StreamingSpec.protocol.spec_handle_failed_response(("x" * StreamingSpec::LIMIT).to_slice, buffer,
        StreamingSpec.env(502))

      buffer.to_s.should eq("<html>")
    end

    it "raises the error an SSE error event carries" do
      expect_raises(CrystalLLM::ServerError, /Rate limit exceeded/) do
        Feed.new.read("event: error\ndata: #{RATE_LIMIT}\n\n")
      end
    end

    it "ignores an error event that is not valid JSON" do
      log = capture_log do
        feed = Feed.new
        feed.read("event: error\ndata: broken\n\n")
        feed.events.should be_empty
      end

      log.should contain("Failed to parse error event")
    end

    it "ignores a data chunk that is not valid JSON" do
      log = capture_log do
        feed = Feed.new
        feed.read("data: {broken\n\n")
        feed.events.should be_empty
      end

      log.should contain("Failed to parse data chunk")
    end

    it "stops at the DONE sentinel without yielding" do
      feed = Feed.new

      feed.read("data: [DONE]\n\n")

      feed.events.should be_empty
      feed.progress.started?.should be_false
    end

    it "accumulates a failed response body until it parses" do
      feed = Feed.new
      failed = StreamingSpec.env(500)

      feed.read(%({"error":{"message":), failed)

      expect_raises(CrystalLLM::ServerError, /Rate limit exceeded/) do
        feed.read(%("Rate limit exceeded"}}), failed)
      end
    end

    it "reports an unknown streaming error when the payload names none" do
      error = expect_raises(CrystalLLM::Error) { Feed.new.read(%(data: {"error":{"code":"x"}}\n\n)) }

      error.response.not_nil!.status.should eq(500)
    end
  end

  describe "the status of a stream error" do
    it "prefers the failed HTTP response status over a generic parsed stream status" do
      response = StreamingSpec.protocol.spec_build_stream_error_response(parsed_error, StreamingSpec.env(429), 500)

      response.status.should eq(429)
      response.body.should eq(parsed_error)
    end

    it "uses the parsed stream status when the HTTP response status is successful" do
      response = StreamingSpec.protocol.spec_build_stream_error_response(parsed_error, StreamingSpec.env, 529)

      response.status.should eq(529)
    end

    it "is 500 when neither names one" do
      response = StreamingSpec.protocol.spec_build_stream_error_response(parsed_error, StreamingSpec.env, nil)

      response.status.should eq(500)
    end

    it "keeps the error body and the request when no status has arrived yet" do
      pending_env = CrystalLLM::Transport::Env.new("post", URI.parse("http://127.0.0.1/v1/chat"),
        request_body: %({"stream":true}))

      response = StreamingSpec.protocol.spec_build_stream_error_response(parsed_error, pending_env, 400)

      response.status.should eq(400)
      response.body.should eq(parsed_error)
      response.env.request_body.should eq(%({"stream":true}))
    end

    it "stores parsed streaming errors on the response env before raising" do
      failed = StreamingSpec.env(429)

      expect_raises(CrystalLLM::RateLimitError, "Rate limit exceeded") do
        StreamingSpec.protocol.spec_raise_stream_error(RATE_LIMIT, parsed_error, failed)
      end

      response = failed.streaming_error_response.not_nil!
      response.status.should eq(429)
      response.body.should eq(parsed_error)
    end

    it "raises the provider error when a failed response body parses to a bare JSON string" do
      failed = StreamingSpec.env(404)

      expect_raises(CrystalLLM::Error, "model unavailable") do
        StreamingSpec.protocol.spec_handle_failed_response(%("model unavailable").to_slice, IO::Memory.new, failed)
      end

      response = failed.streaming_error_response.not_nil!
      response.status.should eq(404)
      response.body.should eq("model unavailable")
    end

    it "reads the status and the message a protocol's stream errors carry" do
      protocol = StreamingSpec.protocol

      protocol.spec_parse_streaming_error(%({"error":{"message":"Slow down","status":429}}))
        .should eq({429, "Slow down"})
      protocol.spec_parse_streaming_error(%({"error":{"message":"Broke"}})).should eq({500, "Broke"})
    end

    it "reads a stream error as a 500 with its message unless a protocol says otherwise" do
      protocol = StreamingSpecPlainChat.new(FakeLLM::Provider.new(FakeLLM.config))

      protocol.spec_parse_streaming_error(%({"message":"Broke"})).should eq({500, "Broke"})
      protocol.spec_parse_streaming_error(%("Broke")).should eq({500, "Broke"})
      protocol.spec_parse_streaming_error(%({"detail":"x"})).should eq({500, "Unknown streaming error"})
    end

    it "reports data that is not JSON as an error that could not be parsed" do
      log = capture_log do
        StreamingSpecPlainChat.new(FakeLLM::Provider.new(FakeLLM.config)).spec_parse_streaming_error("{broken")
          .should eq({500, "Failed to parse error: {broken"})
      end

      log.should contain("Failed to parse streaming error")
    end

    {
      401 => CrystalLLM::UnauthorizedError, 403 => CrystalLLM::ForbiddenError,
      429 => CrystalLLM::RateLimitError, 500 => CrystalLLM::ServerError,
      503 => CrystalLLM::ServiceUnavailableError, 529 => CrystalLLM::OverloadedError,
    }.each do |status, error_class|
      it "raises #{error_class} for a stream error that names status #{status}" do
        feed = Feed.new

        error = expect_raises(CrystalLLM::Error) do
          feed.read(%(data: {"error":{"message":"From the provider","status":#{status}}}\n\n))
        end

        error.class.should eq(error_class)
        error.provider_message.should eq("From the provider")
        error.provider.should eq("fake")
        error.response.not_nil!.status.should eq(status)
      end
    end

    it "keeps the body of a failed response that never parsed as the account of the failure" do
      feed = Feed.new
      failed = StreamingSpec.env(502)
      feed.read("<html>Bad gateway</html>", failed)

      feed.protocol.spec_raise_stream_failure(feed.state, failed)

      response = failed.streaming_error_response.not_nil!
      response.status.should eq(502)
      response.body.should eq("<html>Bad gateway</html>")
    end

    it "stores no error for a stream that ended well" do
      feed = Feed.new
      env = StreamingSpec.env
      feed.read(%(data: {"content":"ok"}\n\n), env)

      feed.protocol.spec_raise_stream_failure(feed.state, env)

      env.streaming_error_response.should be_nil
    end
  end

  describe "retry hints" do
    it "waits as long as a failed stream response asks" do
      replies = [FakeLLM.error(429, "Slow down", headers: {"retry-after-ms" => "1500"}), FakeLLM.chunks("Hello")]
      FakeLLM.with_server(replies) do |provider, requests|
        StreamingSpec.complete(provider).content.should eq("Hello")

        requests.size.should eq(2)
        TransportSpec.delays.should eq([1.5])
      end
    end

    it "waits as long as a rate limit reported inside a stream asks" do
      limited = FakeLLM::Reply.new(body: %(data: {"error":{"message":"Slow down","status":429}}\n\n),
        content_type: "text/event-stream", headers: {"retry-after-ms" => "2500"})
      FakeLLM.with_server([limited, FakeLLM.chunks("Hello")]) do |provider, requests|
        StreamingSpec.complete(provider).content.should eq("Hello")

        requests.size.should eq(2)
        TransportSpec.delays.should eq([2.5])
      end
    end
  end

  describe "the stream state" do
    it "starts over when reset" do
      feed = Feed.new
      feed.read(%({"detail":))
      feed.state.json_body.should be_true

      feed.state.reset

      feed.state.json_body.should be_nil
      feed.state.buffer.empty?.should be_true
      feed.state.stray_error.should be_nil
    end

    it "forgets half an event when reset" do
      feed = Feed.new
      feed.read(%(data: {"content":))

      feed.state.reset
      feed.read(%(data: {"content":"ok"}\n\n))

      feed.contents.should eq(["ok"])
    end

    it "keeps the first stray JSON error among the lines it is given" do
      state = StreamingSpec::StreamState.new

      state.keep_stray_line("not an event".to_slice)
      state.keep_stray_line(%({"note":"still working"}).to_slice)
      state.stray_error.should be_nil
      state.keep_stray_line(%({"error":{"message":"first"}}).to_slice)
      state.keep_stray_line(%({"error":{"message":"second"}}).to_slice)

      state.stray_error.should eq(%({"error":{"message":"first"}}\n))
    end
  end

  describe "logging" do
    it "logs each chunk when stream debugging is on" do
      log = capture_log do
        CrystalLLM.config.log_stream_debug = true
        Feed.new.read(%(data: {"content":"one"}\n\n))
      end

      log.should contain(%(Received chunk: data: {"content":"one"}))
    end

    it "keeps chunks out of the log unless stream debugging is on" do
      log = capture_log { Feed.new.read(%(data: {"content":"one"}\n\n)) }

      log.should_not contain("Received chunk")
    end

    it "logs what the accumulator does and the completed answer of a streamed completion" do
      log = capture_log do
        CrystalLLM.config.log_stream_debug = true
        reply = FakeLLM.stream(
          {model: "fake-1", content: "Hello"},
          {tool_calls: [{index: 0, id: "call_1", name: "weather", arguments: %({"city":"Paris"})}]},
          {usage: {input: 1, output: 2}, finish_reason: "tool_calls"})
        FakeLLM.with_server(reply) { |provider, _requests| StreamingSpec.complete(provider) }
      end

      log.should contain("Received chunk")
      log.should contain("Accumulating tool calls")
      log.should contain("Stream completed: Hello")
    end

    it "writes to the logger of its configuration" do
      io = IO::Memory.new
      global = capture_log do
        config = FakeLLM.config
        config.logger = logger_to(io)
        Feed.new(StreamingSpec.protocol(config)).read("data: {broken\n\n")
      end

      io.to_s.should contain("Failed to parse data chunk")
      global.should_not contain("Failed to parse data chunk")
    end

    it "keeps provider text out of parse failures when log_bodies is false" do
      log = capture_log do
        CrystalLLM.config.log_bodies = false
        feed = Feed.new
        feed.read("data: Private answer\n\n")
        feed.read("event: error\ndata: Private failure\n\n")
        StreamingSpecPlainChat.new(FakeLLM::Provider.new(FakeLLM.config)).spec_parse_streaming_error("Private error")
      end

      log.should_not contain("Private")
      log.should_not contain("Failed to parse")
    end

    it "keeps the completed answer out of the log when log_bodies is false" do
      log = capture_log do
        CrystalLLM.config.log_bodies = false
        FakeLLM.with_server(FakeLLM.chunks("Private answer")) do |provider, _requests|
          StreamingSpec.complete(provider)
        end
      end

      log.should_not contain("Stream completed")
    end

    it "says it is waiting while a bare JSON body is incomplete" do
      log = capture_log { Feed.new.read(%({"error":{"message":)) }

      log.should contain("Waiting for the remaining JSON response bytes")
    end

    it "keeps an accumulating error chunk out of the log unless stream debugging is on" do
      log = capture_log { Feed.new.read(%({"error":{"message":"fake-key), StreamingSpec.env(500)) }

      log.should_not contain("Accumulating error chunk")
    end

    it "logs an accumulating error chunk with its credentials filtered when stream debugging is on" do
      log = capture_log do
        CrystalLLM.config.log_stream_debug = true
        Feed.new.read(%({"error":{"message":"fake-key), StreamingSpec.env(500))
      end

      log.should contain("Accumulating error chunk")
      log.should_not contain("fake-key")
    end
  end
end
