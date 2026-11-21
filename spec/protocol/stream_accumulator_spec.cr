# ported from spec/ruby_llm/protocol/stream_accumulator_spec.rb @ ruby_llm 2.2.3.

require "../spec_helper"

# A citation that counts how often it is read as a Hash.
class StreamAccumulatorSpecCountingCitation < CrystalLLM::Citation
  getter reads = 0

  def to_h : Hash(String, JSON::Any)
    @reads += 1
    super
  end
end

private def accumulator : CrystalLLM::Protocol::StreamAccumulator
  CrystalLLM::Protocol::StreamAccumulator.new
end

private def chunk(content : String? = nil, **options) : CrystalLLM::Chunk
  CrystalLLM::Chunk.new(**options, role: :assistant, content: content)
end

private def call(provider_call_id : String?, name : String?, arguments, **options) : CrystalLLM::ToolCall
  CrystalLLM::ToolCall.new(**options, provider_call_id: provider_call_id, name: name, arguments: arguments)
end

private def stream(*texts : String) : CrystalLLM::Message
  stream = accumulator
  texts.each { |text| stream.add(chunk(text)) }
  stream.to_message(nil)
end

private def no_arguments : Hash(String, JSON::Any)
  {} of String => JSON::Any
end

private UUID_PATTERN = /\A[0-9a-f-]{36}\z/

describe CrystalLLM::Protocol::StreamAccumulator do
  describe "#add" do
    it "keeps provider call IDs separate from invocation IDs while assembling a response" do
      stream = accumulator
      stream.add(chunk("", tool_calls: {0 => call("call_1", "search", "{}")}))

      tool_call = stream.to_message(nil).tool_calls.fetch("call_1")
      tool_call.id.should be_nil
      tool_call.provider_call_id.should eq("call_1")
      tool_call.arguments.should eq(no_arguments)
      tool_call.streaming_arguments?.should be_false
    end

    it "gives an empty provider ID the same fallback in the chunk and completed message" do
      stream = accumulator
      first = chunk("", tool_calls: {0 => call("", "search", "{}")})

      stream.add(first)
      message = stream.to_message(nil)

      generated = first.tool_calls[0].not_nil!.provider_call_id.not_nil!
      generated.should_not be_empty
      message.tool_calls.keys.should eq([generated])
    end

    it "rejects distinct streamed calls that share an ID" do
      stream = accumulator
      stream.add(chunk("", tool_calls: {0 => call("call_1", "search", %({"city":"Paris"}))}))

      expect_raises(CrystalLLM::Error, /Duplicate tool call ID in one response/) do
        stream.add(chunk("", tool_calls: {1 => call("call_1", "search", %({"city":"London"}))}))
      end
    end

    it "keeps complete arguments when a fragment follows them" do
      stream = accumulator
      stream.add(chunk("", tool_calls: {0 => call("call_1", "search", json_hash(%({"city":"Paris"})))}))
      stream.add(chunk("", tool_calls: {0 => call(nil, nil, "", thought_signature: "sig")}))

      tool_call = stream.to_message(nil).tool_calls.fetch("call_1")
      tool_call.arguments.should eq(json_hash(%({"city":"Paris"})))
      tool_call.thought_signature.should eq("sig")
    end

    it "leaves finish_reason nil when a stream closes before its finish event" do
      stream = accumulator
      stream.add(chunk("partial"))

      message = stream.to_message(nil)
      message.content.should eq("partial")
      message.finish_reason.should be_nil
    end

    it "keeps the attachments chunks carry" do
      stream = accumulator
      image = CrystalLLM::Attachment.new(IO::Memory.new("image"), filename: "crystal.png")

      stream.add(chunk("Here it is."))
      stream.add(chunk(attachments: [image]))

      attachments = stream.to_message(nil).attachments
      attachments.size.should eq(1)
      attachments.first.should be(image)
    end

    it "keeps the phase the final chunk carries" do
      stream = accumulator
      stream.add(chunk("Done."))
      stream.add(chunk(phase: "final_answer"))

      stream.to_message(nil).phase.should eq("final_answer")
    end

    it "keeps the native fields of the latest chunk that carries them" do
      stream = accumulator
      stream.add(chunk("a", raw_content: JSON.parse(%([{"type":"text","text":"a"}])),
        raw_reasoning: JSON.parse(%({"id":"rs_1"})), phase: "commentary",
        continuation: JSON.parse(%({"cursor":1}))))
      stream.add(chunk("b", raw_content: JSON.parse(%([{"type":"text","text":"ab"}])),
        raw_reasoning: JSON.parse(%({"id":"rs_2"})), phase: "final_answer",
        continuation: JSON.parse(%({"cursor":2}))))
      stream.add(chunk("c"))

      message = stream.to_message(nil)
      message.raw_content.should eq(JSON.parse(%([{"type":"text","text":"ab"}])))
      message.raw_reasoning.should eq(JSON.parse(%({"id":"rs_2"})))
      message.phase.should eq("final_answer")
      message.continuation.should eq(JSON.parse(%({"cursor":2})))
    end

    it "leaves the native fields nil when no chunk carries them" do
      message = stream("plain")

      message.raw_content.should be_nil
      message.raw_reasoning.should be_nil
      message.phase.should be_nil
      message.continuation.should be_nil
    end

    it "ignores an empty model id from an initial chunk" do
      stream = accumulator

      stream.add(chunk("", model: ""))
      stream.add(chunk("Hi", model: "gpt-5.4-2026-03-05"))

      stream.model.should eq("gpt-5.4-2026-03-05")
      stream.to_message(nil).model.should eq("gpt-5.4-2026-03-05")
    end

    it "keeps the first non-empty model id" do
      stream = accumulator

      stream.add(chunk("Hi"))
      stream.add(chunk("Hi", model: "model-a"))
      stream.add(chunk("!", model: "model-b"))

      stream.to_message(nil).model.should eq("model-a")
    end

    it "handles tool call deltas that omit arguments" do
      stream = accumulator

      stream.add(chunk(tool_calls: {"call_1" => call("call_1", "weather", nil)}))

      stream.to_message(nil).tool_calls["call_1"].not_nil!.arguments.should eq(no_arguments)
    end

    it "keeps interleaved tool call fragments separate by stream key" do
      stream = accumulator

      [
        {1 => call("call_1", "market_data", no_arguments)},
        {2 => call("call_2", "search", no_arguments)},
        {1 => call(nil, nil, %({"symbol":"MNQM26",))},
        {2 => call(nil, nil, %({"query":"market news",))},
        {1 => call(nil, nil, %("interval":"minute"}))},
        {2 => call(nil, nil, %("date":"2026-03-31"}))},
      ].each do |tool_calls|
        stream.add(chunk(tool_calls: tool_calls))
      end

      message = stream.to_message(nil)

      message.tool_calls["call_1"].not_nil!.arguments
        .should eq(json_hash(%({"symbol":"MNQM26","interval":"minute"})))
      message.tool_calls["call_2"].not_nil!.arguments
        .should eq(json_hash(%({"query":"market news","date":"2026-03-31"})))
    end

    it "reads null streamed arguments as none and keeps other values that are not objects as malformed" do
      message = ->(arguments : String) do
        stream = accumulator
        stream.add(chunk(tool_calls: {0 => call("call_1", "now", arguments)}))
        stream.to_message(http_response(200))
      end

      none = message.call("null").tool_calls["call_1"].not_nil!
      none.malformed_arguments?.should be_false
      none.arguments.should eq(no_arguments)
      message.call(%("x")).tool_calls["call_1"].not_nil!.malformed_arguments.should eq(%("x"))
    end

    it "raises ToolCallTruncatedError when a token limit cuts off the last tool call" do
      stream = accumulator
      stream.add(chunk(tool_calls: {0 => call("call_1", "list", %({"path":"/"}))}))
      stream.add(chunk(tool_calls: {1 => call("call_2", "move", %({"from":"a.txt","to))}))
      stream.add(chunk(finish_reason: :max_tokens))

      expect_raises(CrystalLLM::ToolCallTruncatedError) { stream.to_message(nil) }
    end

    it "raises ToolCallTruncatedError when a token limit stops the last tool call before its arguments" do
      stream = accumulator
      response = http_response(200)
      stream.add(chunk(tool_calls: {0 => call("call_1", "move", "")}))
      stream.add(chunk(finish_reason: :max_tokens))

      error = expect_raises(CrystalLLM::ToolCallTruncatedError) { stream.to_message(response) }
      error.response.should be(response)
    end

    it "keeps a call without arguments before the last one when a token limit stops the response" do
      stream = accumulator
      stream.add(chunk(tool_calls: {0 => call("call_1", "now", "")}))
      stream.add(chunk(tool_calls: {1 => call("call_2", "list", %({"path":"/"}))}))
      stream.add(chunk(finish_reason: :max_tokens))

      message = stream.to_message(nil)
      message.tool_calls["call_1"].not_nil!.arguments.should eq(no_arguments)
      message.tool_calls["call_2"].not_nil!.arguments.should eq(json_hash(%({"path":"/"})))
    end

    it "keeps a call without arguments when the response did not stop at a token limit" do
      stream = accumulator
      stream.add(chunk(tool_calls: {0 => call("call_1", "now", "")}))
      stream.add(chunk(finish_reason: :tool_calls))

      tool_call = stream.to_message(nil).tool_calls["call_1"].not_nil!
      tool_call.arguments.should eq(no_arguments)
      tool_call.malformed_arguments?.should be_false
    end

    it "keeps streamed arguments that are not valid JSON on a call with empty arguments" do
      stream = accumulator
      stream.add(chunk(tool_calls: {0 => call("call_1", "weather", %({"city":"Berlin"))}))
      stream.add(chunk(finish_reason: :tool_calls))

      parsed = stream.to_message(http_response(200)).tool_calls["call_1"].not_nil!

      parsed.arguments.should eq(no_arguments)
      parsed.malformed_arguments.should eq(%({"city":"Berlin"))
    end

    it "keeps a malformed call that arrives whole, such as a remote approval request" do
      stream = accumulator
      whole = CrystalLLM::ToolCall.new(provider_call_id: "mcpr_1", name: "deploy", malformed_arguments: %({"env":),
        remote: true)
      stream.add(chunk(tool_calls: {"mcpr_1" => whole}))

      tool_call = stream.to_message(nil).tool_calls["mcpr_1"].not_nil!
      tool_call.malformed_arguments.should eq(%({"env":))
      tool_call.arguments.should eq(no_arguments)
      tool_call.remote?.should be_true
    end

    it "raises ToolCallTruncatedError for any call a token limit leaves without valid JSON" do
      stream = accumulator
      response = http_response(200)
      stream.add(chunk(tool_calls: {0 => call("call_1", "weather", %({"city":"Berlin"))}))
      stream.add(chunk(finish_reason: :max_tokens))

      error = expect_raises(CrystalLLM::ToolCallTruncatedError) { stream.to_message(response) }
      error.response.should be(response)
      error.cause.should be_a(JSON::ParseException)
    end

    it "deduplicates citations repeated across chunks" do
      stream = accumulator
      citation = CrystalLLM::Citation.new(url: "https://example.com", title: "Example")

      stream.add(chunk("Hello", citations: [citation]))
      stream.add(chunk(" world", citations: [citation]))

      stream.to_message(nil).citations.should eq([citation])
    end

    it "reads each citation of a repeated list once to deduplicate it" do
      stream = accumulator
      build = -> do
        Array(CrystalLLM::Citation).new(5) do |index|
          StreamAccumulatorSpecCountingCitation.new(url: "https://example.com/#{index}")
        end
      end
      first = build.call
      repeated = build.call

      stream.add(chunk("Hello", citations: first))
      stream.add(chunk(" world", citations: repeated))
      citations = stream.to_message(nil).citations

      repeated.map(&.as(StreamAccumulatorSpecCountingCitation).reads).should eq([1] * 5)
      citations.size.should eq(5)
      citations.each_with_index { |citation, index| citation.should be(first[index]) }
    end

    it "retains distinct server events without ids and replaces repeated identified events" do
      stream = accumulator
      raw = no_arguments
      [
        CrystalLLM::ServerToolCall.new(raw: raw, type: "tool_result", result: JSON::Any.new("first")),
        CrystalLLM::ServerToolCall.new(raw: raw, type: "tool_result", result: JSON::Any.new("second")),
        CrystalLLM::ServerToolCall.new(raw: raw, type: "remote_call", id: "call_1", result: nil),
        CrystalLLM::ServerToolCall.new(raw: raw, type: "remote_call", id: "call_1", result: JSON::Any.new("done")),
      ].each { |server_call| stream.add(chunk(server_tool_calls: [server_call])) }

      message = stream.to_message(nil)
      message.server_tool_calls.map(&.result.try(&.as_s)).should eq(%w[first second done])
    end

    it "keeps server events that share an id but not a type" do
      stream = accumulator
      raw = no_arguments
      stream.add(chunk(server_tool_calls: [
        CrystalLLM::ServerToolCall.new(raw: raw, type: "web_search", id: "srv_1"),
        CrystalLLM::ServerToolCall.new(raw: raw, type: "web_search_result", id: "srv_1"),
      ]))

      stream.to_message(nil).server_tool_calls.map(&.type).should eq(%w[web_search web_search_result])
    end

    it "resolves citation text spans from the accumulated content" do
      stream = accumulator
      citation = CrystalLLM::Citation.new(url: "https://example.com", start_index: 6, end_index: 11)

      stream.add(chunk("Hello cited world"))
      stream.add(chunk(citations: [citation]))

      resolved = stream.to_message(nil).citations.first
      resolved.text.should eq("cited")
      resolved.url.should eq("https://example.com")
      resolved.start_index.should eq(6)
      resolved.end_index.should eq(11)
      citation.text.should be_nil
    end

    it "preserves the final non-nil finish reason" do
      stream = accumulator

      stream.add(chunk("Hello"))
      stream.add(chunk(finish_reason: "tool_use"))
      stream.add(chunk)

      stream.to_message(nil).finish_reason.should eq("tool_use")
    end

    it "keeps the latest finish reason" do
      stream = accumulator

      stream.add(chunk("Hello", finish_reason: "stop"))
      stream.add(chunk(finish_reason: "max_tokens"))

      stream.to_message(nil).finish_reason.should eq("max_tokens")
    end

    it "merges the token counts chunks report" do
      stream = accumulator
      stream.add(chunk("a", input_tokens: 10))
      stream.add(chunk("b", output_tokens: 2))
      stream.add(chunk("c", output_tokens: 5))

      tokens = stream.to_message(nil).tokens
      tokens.input.should eq(10)
      tokens.output.should eq(5)
    end
  end

  describe "content accumulation" do
    it "joins chunks in the order they arrived" do
      message = stream("just ", "text")

      message.content.should eq("just text")
      message.thinking.should be_nil
    end

    it "leaves markup in the content alone" do
      message = stream("<think>reasoning</think>answer")

      message.content.should eq("<think>reasoning</think>answer")
      message.thinking.should be_nil
    end

    it "reads the text received so far" do
      stream = accumulator
      stream.content.should eq("")

      stream.add(chunk("Hello, "))
      stream.add(chunk)
      stream.add(chunk("world!"))

      stream.content.should eq("Hello, world!")
    end
  end

  describe "#to_message" do
    it "returns an assistant message without content when nothing arrived" do
      message = accumulator.to_message(nil)

      message.role.should eq("assistant")
      message.content.should be_nil
      message.model.should be_nil
      message.thinking.should be_nil
      message.finish_reason.should be_nil
      message.raw.should be_nil
      message.tool_calls.should be_empty
      message.attachments.should be_empty
      message.citations.should be_empty
      message.server_tool_calls.should be_empty
      message.content_filters.should be_empty
    end

    it "keeps the response it was given as raw" do
      stream = accumulator
      response = http_response(200, "data: [DONE]")
      stream.add(chunk("Hi"))

      stream.to_message(response).raw.should be(response)
    end
  end

  describe "content filters" do
    it "keeps a verdict that filtered and otherwise the latest one" do
      stream = accumulator
      stream.add(chunk(content_filters: [
        CrystalLLM::ContentFilter.new(source: "response", category: "violence", severity: "medium", filtered: true),
        CrystalLLM::ContentFilter.new(source: "response", category: "hate", severity: "safe"),
      ]))
      stream.add(chunk(content_filters: [
        CrystalLLM::ContentFilter.new(source: "response", category: "violence", severity: "safe"),
        CrystalLLM::ContentFilter.new(source: "response", category: "hate", severity: "low"),
        CrystalLLM::ContentFilter.new(source: "prompt", category: "hate", severity: "safe"),
      ]))

      filters = stream.to_message(nil).content_filters
      filters.map { |filter| {filter.source, filter.category, filter.severity, filter.filtered?} }.should eq([
        {"response", "violence", "medium", true},
        {"response", "hate", "low", false},
        {"prompt", "hate", "safe", false},
      ])
    end
  end

  describe "thinking deltas" do
    it "keeps the first signature and joins the text" do
      stream = accumulator
      stream.add(chunk(thinking: CrystalLLM::Thinking.new(text: "one ")))
      stream.add(chunk(thinking: CrystalLLM::Thinking.new(signature: "sig-1")))
      stream.add(chunk(thinking: CrystalLLM::Thinking.new(text: "two", signature: "sig-2")))

      thinking = stream.to_message(nil).thinking.not_nil!

      thinking.text.should eq("one two")
      thinking.signature.should eq("sig-1")
    end

    it "keeps a signature that arrives without text" do
      stream = accumulator
      stream.add(chunk("answer", thinking: CrystalLLM::Thinking.new(signature: "sig-1")))

      thinking = stream.to_message(nil).thinking.not_nil!

      thinking.text.should be_nil
      thinking.signature.should eq("sig-1")
    end
  end

  describe "tool call fragments" do
    it "gives an id-less tool call a generated id" do
      stream = accumulator
      stream.add(chunk(tool_calls: {0 => call("", "weather", "")}))

      stream.tool_calls.values.first.provider_call_id.not_nil!.should match(UUID_PATTERN)
    end

    it "keeps parallel id-less tool calls separate and keys them by their generated ids" do
      stream = accumulator
      stream.add(chunk(tool_calls: {0 => call("", "weather", "{}"), 1 => call("", "news", "{}")}))

      stream.tool_calls.values.map(&.name).should eq(%w[weather news])
      stream.tool_calls.keys.should eq(stream.tool_calls.values.map(&.provider_call_id))
    end

    it "keeps text arriving in the same chunk as a tool call" do
      stream = accumulator
      stream.add(chunk("Checking the weather.", tool_calls: {0 => call("call_1", "weather", "{}")}))

      message = stream.to_message(nil)

      message.content.should eq("Checking the weather.")
      message.tool_calls.keys.should eq(["call_1"])
    end

    it "ignores a fragment for a tool call it never saw start" do
      stream = accumulator
      stream.add(chunk(tool_calls: {3 => call(nil, nil, "{}")}))
      stream.add(chunk(tool_calls: {nil => call(nil, nil, "{}")}))

      stream.tool_calls.should be_empty
    end

    it "appends fragments that repeat the id of their tool call" do
      stream = accumulator
      ["", %({"city":), %("Paris"})].each do |arguments|
        stream.add(chunk(tool_calls: {0 => call("call_1", "weather", arguments)}))
      end

      stream.to_message(nil).tool_calls["call_1"].not_nil!.arguments.should eq(json_hash(%({"city":"Paris"})))
    end

    it "replaces a complete tool call that arrives again" do
      stream = accumulator
      tool_call = call("call_1", "weather", json_hash(%({"city":"Rome"})))
      2.times { stream.add(chunk(tool_calls: {"call_1" => tool_call})) }

      message = stream.to_message(nil)
      message.tool_calls.size.should eq(1)
      message.tool_calls["call_1"].not_nil!.arguments.should eq(json_hash(%({"city":"Rome"})))
    end

    it "starts a named tool call that never carries an id" do
      stream = accumulator
      [{"weather", ""}, {nil, %({"city":"Paris"})}].each do |(name, arguments)|
        stream.add(chunk(tool_calls: {0 => call(nil, name, arguments)}))
      end

      tool_call = stream.to_message(nil).tool_calls.values.first
      tool_call.name.should eq("weather")
      tool_call.arguments.should eq(json_hash(%({"city":"Paris"})))
      tool_call.provider_call_id.not_nil!.should match(UUID_PATTERN)
    end

    it "appends fragments that repeat an empty id" do
      stream = accumulator
      [{"weather", ""}, {nil, %({"city":)}, {nil, %("Paris"})}].each do |(name, arguments)|
        stream.add(chunk(tool_calls: {0 => call("", name, arguments)}))
      end

      stream.to_message(nil).tool_calls.values.map { |tool_call| {tool_call.name, tool_call.arguments} }
        .should eq([{"weather", json_hash(%({"city":"Paris"}))}])
    end

    it "treats a nil argument fragment as empty" do
      stream = accumulator
      stream.add(chunk(tool_calls: {0 => call("call_1", "weather", %({"a":))}))
      stream.add(chunk(tool_calls: {0 => call(nil, nil, nil)}))
      stream.add(chunk(tool_calls: {0 => call(nil, nil, "1}")}))

      stream.to_message(nil).tool_calls["call_1"].not_nil!.arguments.should eq(json_hash(%({"a":1})))
    end

    it "adopts a thought signature that arrives with a later fragment" do
      stream = accumulator
      stream.add(chunk(tool_calls: {0 => call("call_1", "weather", "{}")}))
      stream.add(chunk(tool_calls: {0 => call(nil, nil, "", thought_signature: "sig")}))

      stream.to_message(nil).tool_calls["call_1"].not_nil!.thought_signature.should eq("sig")
    end

    it "keeps the first thought signature of a tool call" do
      stream = accumulator
      stream.add(chunk(tool_calls: {0 => call("call_1", "weather", "{", thought_signature: "first")}))
      stream.add(chunk(tool_calls: {0 => call(nil, nil, "}", thought_signature: "second")}))

      tool_call = stream.to_message(nil).tool_calls["call_1"].not_nil!
      tool_call.thought_signature.should eq("first")
      tool_call.arguments.should eq(no_arguments)
    end

    it "keeps hash arguments as they arrived" do
      stream = accumulator
      stream.add(chunk(tool_calls: {0 => call("call_1", "weather", json_hash(%({"city":"Rome"})))}))

      stream.tool_calls["call_1"].streaming_arguments?.should be_false
      stream.to_message(nil).tool_calls["call_1"].not_nil!.arguments.should eq(json_hash(%({"city":"Rome"})))
    end

    it "gives a whole call without a provider id a generated one and tells the chunk" do
      stream = accumulator
      whole = call(nil, "weather", json_hash(%({"city":"Rome"})), namespace: "travel", thought_signature: "sig")
      first = chunk(tool_calls: {0 => whole})

      stream.add(first)

      in_chunk = first.tool_calls[0].not_nil!
      in_chunk.should_not be(whole)
      in_chunk.provider_call_id.not_nil!.should match(UUID_PATTERN)
      in_chunk.name.should eq("weather")
      in_chunk.namespace.should eq("travel")
      in_chunk.thought_signature.should eq("sig")
      in_chunk.arguments.should eq(json_hash(%({"city":"Rome"})))
      in_chunk.streaming_arguments?.should be_false

      message = stream.to_message(nil)
      message.tool_calls.keys.should eq([in_chunk.provider_call_id])
      message.tool_calls.values.first.arguments.should eq(json_hash(%({"city":"Rome"})))
    end

    it "keeps the argument text of a fragment it gives a generated id" do
      stream = accumulator
      first = chunk(tool_calls: {0 => call("", "weather", %({"city":))})

      stream.add(first)
      stream.add(chunk(tool_calls: {0 => call("", nil, %("Oslo"}))}))

      in_chunk = first.tool_calls[0].not_nil!
      in_chunk.arguments_fragment.should eq(%({"city":))
      message = stream.to_message(nil)
      message.tool_calls[in_chunk.provider_call_id].not_nil!.arguments.should eq(json_hash(%({"city":"Oslo"})))
    end

    it "keeps a malformed call that has no provider id" do
      stream = accumulator
      whole = CrystalLLM::ToolCall.new(name: "deploy", malformed_arguments: "[1]")

      stream.add(chunk(tool_calls: {0 => whole}))

      tool_call = stream.to_message(nil).tool_calls.values.first
      tool_call.provider_call_id.not_nil!.should match(UUID_PATTERN)
      tool_call.malformed_arguments.should eq("[1]")
    end

    it "leaves the id of the invocation to the call that carries one" do
      stream = accumulator
      stream.add(chunk(tool_calls: {0 => CrystalLLM::ToolCall.new(id: "tc_1", name: "weather", arguments: "{}")}))

      tool_call = stream.to_message(nil).tool_calls["tc_1"].not_nil!
      tool_call.id.should eq("tc_1")
      tool_call.provider_call_id.should eq("tc_1")
    end

    it "continues the latest tool call when fragments carry no stream key" do
      stream = accumulator
      stream.add(chunk(tool_calls: {"call_1" => call("call_1", "weather", "")}))
      [%({"lat), %(itude": "52.5), %(200", "lon), %(gitude": "13.4050"})].each do |fragment|
        stream.add(chunk(tool_calls: {nil => call(nil, nil, fragment)}))
      end
      stream.add(chunk(tool_calls: {"call_2" => call("call_2", "news", "")}))
      stream.add(chunk(tool_calls: {nil => call(nil, nil, %({"topic":"crystal"}))}))

      message = stream.to_message(nil)
      message.tool_calls["call_1"].not_nil!.arguments
        .should eq(json_hash(%({"latitude":"52.5200","longitude":"13.4050"})))
      message.tool_calls["call_2"].not_nil!.arguments.should eq(json_hash(%({"topic":"crystal"})))
    end

    it "starts tool calls that carry no stream key" do
      stream = accumulator
      stream.add(chunk(tool_calls: {nil => call("call_1", "weather", %({"city":"Rome"}))}))
      stream.add(chunk(tool_calls: {nil => call("call_2", "news", "{")}))
      stream.add(chunk(tool_calls: {nil => call(nil, nil, "}")}))

      message = stream.to_message(nil)
      message.tool_calls.keys.should eq(%w[call_1 call_2])
      message.tool_calls["call_1"].not_nil!.arguments.should eq(json_hash(%({"city":"Rome"})))
      message.tool_calls["call_2"].not_nil!.arguments.should eq(no_arguments)
    end

    it "finds a tool call by its id when a fragment is keyed by it" do
      stream = accumulator
      stream.add(chunk(tool_calls: {nil => call("call_1", "weather", "")}))
      stream.add(chunk(tool_calls: {nil => call("call_2", "news", "")}))
      stream.add(chunk(tool_calls: {"call_1" => call(nil, nil, %({"city":"Rome"}))}))

      message = stream.to_message(nil)
      message.tool_calls["call_1"].not_nil!.arguments.should eq(json_hash(%({"city":"Rome"})))
      message.tool_calls["call_2"].not_nil!.arguments.should eq(no_arguments)
    end

    it "starts another call when a stream index is reused with a new id" do
      stream = accumulator
      stream.add(chunk(tool_calls: {0 => call("call_1", "weather", %({"city":"Rome"}))}))
      stream.add(chunk(tool_calls: {0 => call("call_2", "news", "{")}))
      stream.add(chunk(tool_calls: {0 => call(nil, nil, "}")}))

      message = stream.to_message(nil)
      message.tool_calls.keys.should eq(%w[call_1 call_2])
      message.tool_calls["call_1"].not_nil!.arguments.should eq(json_hash(%({"city":"Rome"})))
    end

    it "preserves the namespace and remote flag of a call" do
      stream = accumulator
      stream.add(chunk(tool_calls: {0 => call("call_1", "screenshot", "", namespace: :computer, remote: true)}))
      stream.add(chunk(tool_calls: {0 => call(nil, nil, %({"full":true}))}))
      stream.add(chunk(tool_calls: {1 => call("call_2", "weather", "{}")}))

      message = stream.to_message(nil)
      remote = message.tool_calls["call_1"].not_nil!
      remote.namespace.should eq("computer")
      remote.qualified_name.should eq("computer_screenshot")
      remote.remote?.should be_true
      remote.arguments.should eq(json_hash(%({"full":true})))
      local = message.tool_calls["call_2"].not_nil!
      local.namespace.should be_nil
      local.remote?.should be_false
    end

    it "builds new calls for the message and leaves its own alone" do
      stream = accumulator
      stream.add(chunk(tool_calls: {0 => call("call_1", "weather", %({"city":"Rome"}))}))

      first = stream.to_message(nil).tool_calls["call_1"].not_nil!
      second = stream.to_message(nil).tool_calls["call_1"].not_nil!

      first.should_not be(second)
      first.streaming_arguments?.should be_false
      stream.tool_calls["call_1"].arguments_fragment.should eq(%({"city":"Rome"}))
    end
  end

  describe "debug logging" do
    it "logs each chunk through the log it was given" do
      lines = [] of String
      log = CrystalLLM::Protocol::StreamAccumulator::Log.new { |message| lines << message.call; nil }
      stream = CrystalLLM::Protocol::StreamAccumulator.new(log: log)

      stream.add(chunk(tool_calls: {0 => call("call_1", "weather", "{}")}))

      lines.size.should eq(3)
      lines.any?(&.includes?("Accumulating tool calls")).should be_true
    end

    it "does not build the message when it has no log" do
      stream = accumulator

      stream.add(chunk("quiet"))

      stream.content.should eq("quiet")
    end
  end

  describe "citation spans" do
    it "leaves a citation alone when the span falls outside the content" do
      stream = accumulator
      citation = CrystalLLM::Citation.new(url: "https://example.test", start_index: 100, end_index: 200)
      stream.add(chunk("short", citations: [citation]))

      citations = stream.to_message(nil).citations
      citations.first.should be(citation)
      citations.first.text.should be_nil
    end

    it "leaves a citation alone when it already has its text" do
      stream = accumulator
      citation = CrystalLLM::Citation.new(url: "https://example.test", text: "given", start_index: 0, end_index: 5)
      stream.add(chunk("short", citations: [citation]))

      citations = stream.to_message(nil).citations
      citations.first.should be(citation)
      citations.first.text.should eq("given")
    end

    it "leaves a citation alone when it has only one end of a span" do
      stream = accumulator
      starts = CrystalLLM::Citation.new(url: "https://example.test/a", start_index: 0)
      ends = CrystalLLM::Citation.new(url: "https://example.test/b", end_index: 5)
      stream.add(chunk("short", citations: [starts, ends]))

      stream.to_message(nil).citations.map(&.text).should eq([nil, nil])
    end

    it "keeps citations that differ only in their span" do
      stream = accumulator
      stream.add(chunk("Hello cited world", citations: [
        CrystalLLM::Citation.new(url: "https://example.test", start_index: 0, end_index: 5),
        CrystalLLM::Citation.new(url: "https://example.test", start_index: 12, end_index: 17),
      ]))

      stream.to_message(nil).citations.map(&.text).should eq(%w[Hello world])
    end
  end
end
