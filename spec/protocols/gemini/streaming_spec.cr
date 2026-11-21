require "../../spec_helper"
require "../../support/gemini_provider"

# Reads the private stream error mapping.
private class StreamingSpecProtocol < CrystalLLM::Protocols::Gemini
  def streaming_error(data : String) : {Int32?, String?}?
    parse_streaming_error(data)
  end
end

private def protocol(model : CrystalLLM::Model? = GeminiSpec.model) : StreamingSpecProtocol
  StreamingSpecProtocol.new(GeminiSpec.provider, model)
end

private def json(text : String) : JSON::Any
  JSON.parse(text)
end

private def event(text : String) : Hash(String, JSON::Any)
  JSON.parse(text).as_h
end

# The message a stream of *events* assembles into.
private def accumulate(events : Array(String)) : CrystalLLM::Message
  subject = protocol
  accumulator = CrystalLLM::Protocol::StreamAccumulator.new
  events.each { |text| accumulator.add(subject.build_chunk(event(text))) }
  accumulator.to_message(nil)
end

private def encoded(text : String) : String
  Base64.strict_encode(text)
end

# Streams *replies* through the provider and returns the message, the
# chunks, and the requests.
private def stream(*replies : FakeLLM::Reply) : {CrystalLLM::Message, Array(CrystalLLM::Chunk), Array(TransportSpec::Request)}
  chunks = [] of CrystalLLM::Chunk
  message = nil
  seen = [] of TransportSpec::Request
  GeminiSpec.with_server(*replies) do |provider, requests|
    begin
      message = provider.complete([GeminiSpec.user("Hi")], tools: GeminiSpec.tools, temperature: nil,
        model: GeminiSpec.model) { |chunk| chunks << chunk }
    ensure
      seen.concat(requests)
    end
  end
  {message.not_nil!, chunks, seen}
end

private def sse(body : String) : FakeLLM::Reply
  FakeLLM::Reply.new(body: body, content_type: "text/event-stream")
end

# Ports spec/ruby_llm/protocols/gemini/streaming_spec.rb @ ruby_llm 2.2.3.
describe CrystalLLM::Protocols::Gemini::Streaming do
  it "captures cached token usage on chunks when present" do
    chunk = protocol.build_chunk(event(%({"candidates": [{"content": {"parts": [{"text": "hello"}]}}],
      "usageMetadata": {"promptTokenCount": 10, "candidatesTokenCount": 4, "cachedContentTokenCount": 6},
      "modelVersion": "gemini-2.5-flash"})))

    chunk.tokens.input.should eq(4)
    chunk.tokens.output.should eq(4)
    chunk.tokens.cache_read.should eq(6)
  end

  it "carries a generated image on the chunk that delivers it" do
    chunk = protocol.build_chunk(event(%({"candidates": [{
      "content": {"parts": [{"inlineData": {"mimeType": "image/png", "data": "#{encoded("image")}"}}]},
      "finishReason": "STOP"}]})))

    chunk.attachments.map(&.filename).should eq(["gemini_attachment_1.png"])
    chunk.attachments.first.content.should eq("image")
  end

  it "counts the web searches the final chunk grounds on" do
    subject = protocol
    text_chunk = subject.build_chunk(event(%({"candidates": [{"content": {"parts": [{"text": "Ruby"}]}}]})))
    final_chunk = subject.build_chunk(event(%({"candidates": [{
      "content": {"parts": [{"text": " 4.0.7"}]}, "finishReason": "STOP",
      "groundingMetadata": {"webSearchQueries": ["\\"Ruby 4.0.7\\" released"]}}],
      "usageMetadata": {"promptTokenCount": 408, "candidatesTokenCount": 171}})))

    text_chunk.tokens.server_tool_use.should be_nil
    final_chunk.tokens.server_tool_use.should eq({"web_search_requests" => 1})
  end

  it "places streamed citations in the text streamed so far" do
    grounding = %({"groundingChunks": [{"web": {"uri": "https://ruby-lang.org", "title": "Ruby"}}],
      "groundingSupports": [{"segment": {"startIndex": 17, "endIndex": 36, "text": "It dates from 1995."},
                             "groundingChunkIndices": [0]}]})
    message = accumulate([
      %({"candidates": [{"content": {"parts": [{"text": "Matz créa Ruby. "}]}}]}),
      %({"candidates": [{"content": {"parts": [{"text": "It dates from 1995."}]}, "finishReason": "STOP",
         "groundingMetadata": #{grounding}}]}),
    ])

    message.citations.map(&.to_h).should eq([json(%({"url": "https://ruby-lang.org", "title": "Ruby",
      "text": "It dates from 1995.", "start_index": 16, "end_index": 35, "source_index": 0})).as_h])
    message.content.not_nil![16...35].should eq("It dates from 1995.")
  end

  it "continues the last text part across events without losing earlier part boundaries" do
    first = event(%({"candidates": [{"content": {"parts": [{"text": "前言。Ruby"}, {"text": "甲😀Ru"}]}}]}))
    final = event(%({"candidates": [{"content": {"parts": [{"text": "by"}]}, "finishReason": "STOP",
      "groundingMetadata": {"groundingChunks": [{"web": {"uri": "https://ruby-lang.org"}}],
        "groundingSupports": [{"segment": {"partIndex": 1, "startIndex": #{"甲😀".bytesize},
          "endIndex": #{"甲😀Ruby".bytesize}, "text": "Ruby"}, "groundingChunkIndices": [0]}]}}]}))
    subject = protocol
    accumulator = CrystalLLM::Protocol::StreamAccumulator.new
    [first, final].each { |data| accumulator.add(subject.build_chunk(data)) }
    message = accumulator.to_message(nil)
    citation = message.citations.first

    message.content.should eq("前言。Ruby甲😀Ruby")
    {citation.start_index, citation.end_index}.should eq({9, 13})
    message.content.not_nil![citation.start_index.not_nil!...citation.end_index.not_nil!].should eq(citation.text)
    first["candidates"][0]["content"]["parts"][1]["text"].should eq("甲😀Ru")
  end

  it "keeps thinking and media parts separate from continued visible text" do
    message = accumulate([
      %({"candidates": [{"content": {"parts": [{"text": "hidden", "thought": true}]}}]}),
      %({"candidates": [{"content": {"parts": [
        {"text": " thought", "thought": true}, {"text": "前言。", "thought": false},
        {"inlineData": {"mimeType": "image/png", "data": "#{encoded("image")}"}}, {"text": "Ru"}]}}]}),
      %({"candidates": [{"content": {"parts": [{"text": "by", "thought": false}]}, "finishReason": "STOP",
        "groundingMetadata": {"groundingChunks": [{"web": {"uri": "https://ruby-lang.org"}}],
          "groundingSupports": [{"segment": {"partIndex": 3, "endIndex": 4, "text": "Ruby"},
                                 "groundingChunkIndices": [0]}]}}]}),
    ])
    citation = message.citations.first

    message.content.should eq("前言。Ruby")
    {citation.start_index, citation.end_index}.should eq({3, 7})
    message.content.not_nil![3...7].should eq("Ruby")
  end

  it "starts a visible part when a thinking fragment ends in an earlier event" do
    subject = protocol
    subject.build_chunk(event(%({"candidates": [{"content": {"parts": [{"text": "hidden", "thought": true}]}}]})))
    chunk = subject.build_chunk(event(%({"candidates": [{
      "content": {"parts": [{"text": "Ruby"}]}, "finishReason": "STOP",
      "groundingMetadata": {"groundingChunks": [{"web": {"uri": "https://ruby-lang.org"}}],
        "groundingSupports": [{"segment": {"partIndex": 1, "endIndex": 4, "text": "Ruby"},
                               "groundingChunkIndices": [0]}]}}]})))

    chunk.content.should eq("Ruby")
    chunk.citations.map { |citation| {citation.start_index, citation.end_index} }.should eq([{0, 4}])
  end

  it "streams the search suggestions on the live search call only" do
    suggestions = %(<style>.container { display: flex; }</style><div class="container">Ruby 4.0.7</div>)
    chunk = protocol.build_chunk(event(%({"candidates": [{
      "content": {"parts": [{"text": "Ruby 4.0.7"}]}, "finishReason": "STOP",
      "groundingMetadata": {"searchEntryPoint": {"renderedContent": #{suggestions.to_json}},
                            "webSearchQueries": ["\\"Ruby 4.0.7\\" released"]}}]})))
    search = chunk.server_tool_calls.find { |call| call.type == "google_search" }.not_nil!

    search.search_suggestions.should eq(suggestions)
    search.to_h.to_json.should_not contain("container")
  end

  it "drops search suggestions from the streamed parts it keeps for replay" do
    subject = protocol
    subject.build_chunk(event(%({"candidates": [{"content": {"parts": [
      {"thoughtSignature": "sig-2", "toolResponse": {"toolType": "GOOGLE_SEARCH_WEB", "id": "call_1",
        "response": {"search_suggestions": "<style></style>"}}},
      {"executableCode": {"language": "PYTHON", "code": "print(4)"}}]}}]})))
    chunk = subject.build_chunk(event(
      %({"candidates": [{"content": {"parts": [{"text": "4"}]}, "finishReason": "STOP"}]})))

    raw_content = chunk.raw_content.not_nil!
    raw_content[0]["toolResponse"]["response"].as_h.should be_empty
    raw_content.as_a.size.should eq(3)
  end

  it "signs a streamed agentic video answer with its own signature, not a navigation step" do
    subject = protocol
    navigation = [%({"thoughtSignature": "sig_A", "toolCall": {"id": "call_1"}}),
                  %({"thoughtSignature": "sig_B", "toolResponse": {"id": "call_1"}})]
    navigation_chunks = navigation.map do |part|
      subject.build_chunk(event(%({"candidates": [{"content": {"parts": [#{part}]}}]})))
    end
    chunk = subject.build_chunk(event(%({"candidates": [{
      "content": {"parts": [{"text": "Waves roll onto a beach.", "thoughtSignature": "sig_E"}]},
      "finishReason": "STOP"}],
      "usageMetadata": {"promptTokenCount": 300, "candidatesTokenCount": 9, "toolUsePromptTokenCount": 1200}})))

    navigation_chunks.map(&.thinking).should eq([nil, nil])
    chunk.thinking.not_nil!.signature.should eq("sig_E")
    chunk.raw_content.should be_nil
    chunk.tokens.input.should eq(1500)
  end

  it "preserves raw finishReason on chunks" do
    chunk = protocol.build_chunk(event(
      %({"candidates": [{"finishReason": "MAX_TOKENS", "content": {"parts": [{"text": "hello"}]}}]})))

    chunk.finish_reason.should eq("max_tokens")
  end

  describe "#parse_streaming_error" do
    it "parses error objects" do
      status, message = protocol.streaming_error({error: {code: 429, message: "Quota exceeded"}}.to_json).not_nil!

      status.should eq(429)
      message.should eq("Quota exceeded")
    end

    it "handles a body that parses to a bare JSON string" do
      status, message = protocol.streaming_error(%("model unavailable")).not_nil!

      status.should be_nil
      message.should eq("model unavailable")
    end

    it "handles a string error value" do
      status, message = protocol.streaming_error({error: "model unavailable"}.to_json).not_nil!

      status.should be_nil
      message.should eq("model unavailable")
    end

    # Addition: an error object that is not wrapped in "error".
    it "reads a bare error object" do
      protocol.streaming_error(%({"code": 503, "message": "Overloaded"})).should eq({503, "Overloaded"})
    end

    # Addition: data that is not JSON.
    it "answers 500 for data that is not JSON" do
      result = nil
      output = capture_log do
        CrystalLLM.config.log_bodies = true
        result = protocol.streaming_error("not json")
      end

      result.should eq({500, "Failed to parse error: not json"})
      output.should contain("Failed to parse streaming error")
    end

    # Addition: an error event in a stream, whose numeric code is the status.
    it "raises the error an error event names by its code" do
      reply = sse(%(event: error\ndata: {"error":{"code":503,"message":"unavailable"}}\n\n))

      error = expect_raises(CrystalLLM::ServiceUnavailableError, /unavailable/) { stream(reply) }
      error.response.not_nil!.status.should eq(503)
    end

    # Addition: an error among the data events.
    it "raises the error a data event carries" do
      reply = FakeLLM.stream({error: {code: 429, message: "Quota exceeded", status: "RESOURCE_EXHAUSTED"}},
        done: false)

      expect_raises(CrystalLLM::RateLimitError, /Quota exceeded/) { stream(reply) }
    end

    # Addition: an error without a code is a server error.
    it "raises a server error for an error without a code" do
      reply = FakeLLM.stream({error: "model unavailable"}, done: false)

      expect_raises(CrystalLLM::ServerError, /model unavailable/) { stream(reply) }
    end

    # Addition: an error event that cannot be read is logged, and the stream goes on.
    it "logs an error event it cannot parse and keeps streaming" do
      reply = sse(%(event: error\ndata: not json\n\n) +
                  %(data: {"candidates":[{"content":{"parts":[{"text":"Hello"}]},"finishReason":"STOP"}]}\n\n))
      message = nil

      output = capture_log do
        CrystalLLM.config.log_bodies = true
        message, _chunks, _requests = stream(reply)
      end

      message.not_nil!.content.should eq("Hello")
      output.should contain("Failed to parse error event")
    end
  end

  # Additions: what the upstream examples leave out of a chunk.
  describe "#build_chunk" do
    it "reads the role, the model, and the text" do
      chunk = protocol.build_chunk(event(
        %({"candidates": [{"content": {"parts": [{"text": "Hel"}, {"text": "lo"}]}}], "modelVersion": "gemini-x"})))

      chunk.role.should eq("assistant")
      chunk.model.should eq("gemini-x")
      chunk.content.should eq("Hello")
      chunk.thinking.should be_nil
      chunk.tool_calls.should be_empty
      chunk.attachments.should be_empty
      chunk.citations.should be_empty
      chunk.finish_reason.should be_nil
      chunk.continuation.should be_nil
      chunk.server_tool_calls.should be_empty
      chunk.raw_content.should be_nil
    end

    it "reads nothing from an event without a candidate" do
      chunk = protocol.build_chunk(event(%({"usageMetadata": {"promptTokenCount": 3}})))

      chunk.content.should be_nil
      chunk.tokens.input.should eq(3)
      chunk.tokens.output.should be_nil
    end

    it "keeps thoughts apart from the text and reads their signature" do
      chunk = protocol.build_chunk(event(%({"candidates": [{"content": {"parts": [
        {"text": "Let me think. ", "thought": true}, {"text": "Four", "thoughtSignature": "sig"}]}}]})))

      chunk.content.should eq("Four")
      chunk.thinking.not_nil!.text.should eq("Let me think. ")
      chunk.thinking.not_nil!.signature.should eq("sig")
    end

    it "leaves the files of a thought out of the attachments" do
      chunk = protocol.build_chunk(event(%({"candidates": [{"content": {"parts": [
        {"thought": true, "inlineData": {"mimeType": "image/png", "data": "#{encoded("draft")}"}},
        {"fileData": {"fileUri": "https://files.example/final", "mimeType": "image/png"}}]}}]})))

      chunk.attachments.map(&.filename).should eq(["gemini_attachment_1.png"])
      chunk.attachments.first.url?.should be_true
    end

    it "reads tool calls with their signatures" do
      chunk = protocol.build_chunk(event(%({"candidates": [{"content": {"parts": [
        {"functionCall": {"name": "weather", "args": {"city": "Zurich"}}, "thoughtSignature": "sig"},
        {"functionCall": {"name": "local_time", "args": {}}}]}, "finishReason": "STOP"}]})))

      calls = chunk.tool_calls.to_a
      calls.map(&.name).should eq(%w[weather local_time])
      calls.map(&.thought_signature).should eq(["sig", nil])
      calls.first.arguments.should eq(json(%({"city": "Zurich"})).as_h)
      chunk.thinking.not_nil!.signature.should eq("sig")
    end

    it "counts thinking tokens as output" do
      chunk = protocol.build_chunk(event(%({"candidates": [{"content": {"parts": [{"text": "Hi"}]}}],
        "usageMetadata": {"promptTokenCount": 7, "candidatesTokenCount": 4, "thoughtsTokenCount": 9}})))

      chunk.tokens.input.should eq(7)
      chunk.tokens.output.should eq(13)
      chunk.tokens.thinking.should eq(9)
    end

    it "maps the finish reasons and the block reason" do
      subject = protocol
      reason = ->(text : String) { subject.build_chunk(event(text)).finish_reason }

      reason.call(%({"candidates": [{"finishReason": "STOP"}]})).should eq("stop")
      reason.call(%({"candidates": [{"finishReason": "SAFETY"}]})).should eq("content_filter")
      reason.call(%({"candidates": [{"finishReason": "MALFORMED_FUNCTION_CALL"}]})).should eq(
        "malformed_function_call")
      reason.call(%({"promptFeedback": {"blockReason": "PROHIBITED_CONTENT"}})).should eq("content_filter")
    end

    it "carries the continuation token of a paused answer, and its parts for replay" do
      chunk = protocol.build_chunk(event(%({"candidates": [{"content": {"parts": [{"text": "Partial"}]},
        "finishReason": "CONTINUATION", "continuationToken": "next"}]})))

      chunk.continuation.should eq("next")
      chunk.finish_reason.should be_nil
      chunk.raw_content.should eq(json(%([{"text": "Partial"}])))
    end

    it "ignores a token on an answer that is not paused" do
      chunk = protocol.build_chunk(event(%({"candidates": [{"content": {"parts": [{"text": "Done"}]},
        "finishReason": "STOP", "continuationToken": "checkpoint"}]})))

      chunk.continuation.should be_nil
      chunk.raw_content.should be_nil
    end

    it "reports the server tool calls and the parts to replay when the stream ends" do
      subject = protocol
      code = %({"executableCode": {"language": "PYTHON", "code": "print(4)"}})
      result = %({"codeExecutionResult": {"outcome": "OUTCOME_OK", "output": "4"}})
      first = subject.build_chunk(event(%({"candidates": [{"content": {"parts": [#{code}]}}]})))
      second = subject.build_chunk(event(%({"candidates": [{"content": {"parts": [#{result}]}}]})))
      final = subject.build_chunk(event(%({"candidates": [{"content": {"parts": [{"text": "4"}]},
        "finishReason": "STOP", "urlContextMetadata": {"urlMetadata": [{"retrievedUrl": "https://example.com"}]}}]})))

      first.server_tool_calls.should be_empty
      second.raw_content.should be_nil
      final.server_tool_calls.map(&.type).should eq(%w[executable_code code_execution_result url_context])
      final.server_tool_calls[0].input.should eq(json(code)["executableCode"])
      final.server_tool_calls[1].result.should eq(json(result)["codeExecutionResult"])
      final.raw_content.should eq(json(%([#{code}, #{result}, {"text": "4"}])))
    end

    it "keeps the search an earlier event reported for the end of the stream" do
      subject = protocol
      subject.build_chunk(event(%({"candidates": [{"content": {"parts": [{"text": "Ruby"}]},
        "groundingMetadata": {"webSearchQueries": ["ruby"],
          "groundingChunks": [{"web": {"uri": "https://ruby-lang.org"}}]}}]})))
      final = subject.build_chunk(event(%({"candidates": [{"content": {"parts": [{"text": "!"}]},
        "finishReason": "STOP"}]})))

      final.server_tool_calls.map(&.type).should eq(["google_search"])
      final.server_tool_calls.first.input.should eq(json(%({"queries": ["ruby"]})))
      final.raw_content.should be_nil
    end
  end

  # Additions: a streamed completion against a local server.
  describe "a streamed completion" do
    it "posts to streamGenerateContent and assembles the message" do
      reply = FakeLLM.stream(
        {candidates:   [{content: {role: "model", parts: [{text: "Thinking", thought: true}]}}],
         modelVersion: "gemini-2.5-flash"},
        {candidates: [{content: {role: "model", parts: [{text: "Hel"}]}}], modelVersion: "gemini-2.5-flash"},
        {candidates: [{content: {role: "model", parts: [{text: "lo", thoughtSignature: "sig"}]},
                       finishReason: "STOP"}],
         usageMetadata: {promptTokenCount: 5, candidatesTokenCount: 2, thoughtsTokenCount: 3},
         modelVersion:  "gemini-2.5-flash"},
        done: false)

      message, chunks, requests = stream(reply)

      requests.size.should eq(1)
      requests.first.method.should eq("POST")
      requests.first.resource.should eq("/v1beta/models/gemini-2.5-flash:streamGenerateContent?alt=sse")
      requests.first.headers["x-goog-api-key"].should eq("test-key")
      JSON.parse(requests.first.body)["contents"].should eq(
        json(%([{"role": "user", "parts": [{"text": "Hi"}]}])))

      chunks.compact_map(&.content).should eq(%w[Hel lo])
      # Chat numbers the chunks (`Chunk#index`); the provider leaves them unnumbered.
      chunks.size.should eq(3)
      chunks.map(&.index).should eq([nil, nil, nil])
      message.role.should eq("assistant")
      message.content.should eq("Hello")
      message.thinking.not_nil!.text.should eq("Thinking")
      message.thinking.not_nil!.signature.should eq("sig")
      message.model.should eq("gemini-2.5-flash")
      message.finish_reason.should eq("stop")
      message.tokens.input.should eq(5)
      message.tokens.output.should eq(5)
      message.tokens.thinking.should eq(3)
      message.raw_content.should be_nil
    end

    it "assembles streamed tool calls" do
      reply = FakeLLM.stream(
        {candidates: [{content: {role: "model", parts: [
          {functionCall: {name: "weather", args: {city: "Zurich"}}, thoughtSignature: "sig"},
        ]}}]},
        {candidates: [{content: {role: "model", parts: [{functionCall: {name: "local_time", args: {} of String => String}}]},
                       finishReason: "STOP"}]},
        done: false)

      message, _chunks, _requests = stream(reply)

      message.tool_calls.to_a.map(&.name).should eq(%w[weather local_time])
      message.tool_calls.to_a.map(&.thought_signature).should eq(["sig", nil])
      message.tool_calls.to_a.first.arguments.should eq(json(%({"city": "Zurich"})).as_h)
    end
  end
end
