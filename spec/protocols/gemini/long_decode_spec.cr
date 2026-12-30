# ported from spec/ruby_llm/protocols/gemini/long_decode_spec.rb @ ruby_llm 2.3.0.
#
# Upstream drives these through Chat. Here they go through the provider and
# a local server: Chat's usage entries are what the usage recorder receives,
# its progress what the progress recorder receives, and a follow-up turn is
# another completion, prepared as Chat prepares it. What only Chat does
# (message history and hooks) is left to Chat's specs; the examples of chunk
# indices, a fallback model and `cancel` build a chat.

require "../../spec_helper"
require "../../support/gemini_provider"

private MODEL_ID = "gemini-2.5-flash"

private alias Entry = CrystalLLM::Accounting::Usage::Entry

private class LongDecodeSpecOwner
  include CrystalLLM::Accounting::Usage::Owner
end

private def model(id : String = MODEL_ID) : CrystalLLM::Model
  CrystalLLM::Model.build(id: id, name: id, provider: "gemini", pricing: JSON.parse(
    %({"text_tokens": {"standard": {"input_per_million": 1.0, "output_per_million": 2.0,
      "cache_read_input_per_million": 0.5}}})).as_h)
end

private def json(text : String) : JSON::Any
  JSON.parse(text)
end

# One generateContent answer. *parts* is JSON text; by default the one text
# part holding *text*.
private def hop(text : String? = nil, *, reason : String = "STOP", token : String? = nil, parts : String? = nil,
                input : Int32 = 10, output : Int32 = 2, thinking : Int32 = 0) : JSON::Any
  parts ||= [{text: text.to_s}].to_json
  candidate = json(%({"content": {"role": "model", "parts": #{parts}}, "finishReason": #{reason.to_json}}))
  candidate.as_h["continuationToken"] = JSON::Any.new(token) if token
  json(%({"candidates": [#{candidate.to_json}], "modelVersion": #{MODEL_ID.to_json}, "usageMetadata": {
    "promptTokenCount": #{input}, "candidatesTokenCount": #{output}, "thoughtsTokenCount": #{thinking}}}))
end

# An answer with two text parts, the second grounded on one page.
private def grounded_hop(prefix : String, text : String, *, reason : String = "STOP",
                         token : String? = nil) : JSON::Any
  body = hop(parts: [{text: prefix}, {text: text}].to_json, reason: reason, token: token)
  body["candidates"][0].as_h["groundingMetadata"] = json({
    groundingChunks:   [{web: {uri: "https://ruby-lang.org"}}],
    groundingSupports: [{segment: {partIndex: 1, endIndex: text.bytesize, text: text}, groundingChunkIndices: [0]}],
  }.to_json)
  body
end

private def reply(body : JSON::Any) : FakeLLM::Reply
  FakeLLM.json(body)
end

private def stream(*events : JSON::Any) : FakeLLM::Reply
  FakeLLM::Reply.new(body: events.map { |event| "data: #{event.to_json}\n\n" }.join,
    content_type: "text/event-stream")
end

private def reply(body : JSON::Any, streaming : Bool) : FakeLLM::Reply
  streaming ? stream(body) : reply(body)
end

private def user(text : String) : CrystalLLM::Message
  GeminiSpec.user(text)
end

# Answers the nth request with the nth reply, and yields a provider that
# does not retry and the request bodies received so far.
private def with_hops(replies : Array(FakeLLM::Reply), instrumenter : CrystalLLM::Instrumenter? = nil,
                      & : CrystalLLM::Provider, Array(TransportSpec::Request) ->) : Nil
  GeminiSpec.with_base(replies) do |base, requests|
    config = GeminiSpec.config("#{base}/v1beta")
    config.max_retries = 0
    config.instrumenter = instrumenter
    yield GeminiSpec.provider(config).as(CrystalLLM::Provider), requests
  end
end

# As `with_hops`, yielding a chat on the provider.
private def with_chat(replies : Array(FakeLLM::Reply),
                      & : CrystalLLM::Chat, Array(TransportSpec::Request) ->) : Nil
  GeminiSpec.with_base(replies) do |base, requests|
    config = GeminiSpec.config("#{base}/v1beta")
    config.max_retries = 0
    config.openai_api_key = "test"
    config.openai_api_base = "#{base}/openai"
    CrystalLLM::Provider.register(:gemini, CrystalLLM::Providers::Gemini)
    CrystalLLM::Provider.register(:openai, CrystalLLM::Providers::OpenAI)
    yield CrystalLLM::Context.new(config).chat(model: MODEL_ID, provider: "gemini"), requests
  end
end

private def bodies(requests : Array(TransportSpec::Request)) : Array(JSON::Any)
  requests.map { |request| JSON.parse(request.body) }
end

private def with_token(body : JSON::Any, token : String) : JSON::Any
  JSON::Any.new(body.as_h.merge({"continuationToken" => JSON::Any.new(token)}))
end

# Completes *messages* as Chat does, with a large output limit.
private def complete(provider : CrystalLLM::Provider, messages : Array(CrystalLLM::Message) = [user("Think")], *,
                     entries : Array(Entry)? = nil, progress : Array(CrystalLLM::Message)? = nil,
                     provider_options : CrystalLLM::Protocol::Payload = CrystalLLM::Protocol::Payload.new,
                     before_request = [] of CrystalLLM::Protocol::BeforeRequest,
                     on_chunk : CrystalLLM::Protocol::ChunkHandler? = nil) : CrystalLLM::Message
  usage_recorder = entries.try { |list| ->(entry : Entry) { list << entry; nil } }
  progress_recorder = progress.try { |list| ->(message : CrystalLLM::Message) { list << message; nil } }
  provider.complete(messages, tools: GeminiSpec.tools, temperature: nil, model: model, max_output_tokens: 262_144,
    provider_options: provider_options, before_request: before_request, usage_recorder: usage_recorder,
    progress_recorder: progress_recorder, on_chunk: on_chunk)
end

# Renders *messages* as Chat does: prepared for the model first.
private def render(provider : CrystalLLM::Provider, messages : Array(CrystalLLM::Message)) : JSON::Any
  messages = provider.preprocess_messages(messages, model: model)
  JSON::Any.new(provider.render(messages, tools: GeminiSpec.tools, temperature: nil, model: model))
end

private def spans(message : CrystalLLM::Message) : Array(Array(Int64?))
  message.citations.map { |citation| [citation.start_index, citation.end_index] }
end

private def cited_text(message : CrystalLLM::Message, citation : CrystalLLM::Citation) : String
  message.content.not_nil![citation.start_index.not_nil!...citation.end_index.not_nil!]
end

describe CrystalLLM::Protocols::Gemini::LongDecode do
  it "continues an empty thinking hop and records one completed assistant turn" do
    with_hops([reply(hop(reason: "CONTINUATION", token: "next", output: 0, thinking: 8)), reply(hop("Answer"))]) do |provider, requests|
      progress = [] of CrystalLLM::Message

      message = complete(provider, progress: progress)

      message.content.should eq("Answer")
      message.finish_reason.should eq("stop")
      progress.size.should eq(1)
      sent = bodies(requests)
      sent.last.should eq(with_token(sent.first, "next"))
    end
  end

  it "assembles several hops using only the latest token and the original request" do
    replies = [reply(hop("One ", reason: "CONTINUATION", token: "first")),
               reply(hop("two ", reason: "CONTINUATION", token: "second")), reply(hop("three"))]
    with_hops(replies) do |provider, requests|
      hooks = 0
      hook = ->(payload : CrystalLLM::Protocol::Payload) { payload["tag"] = JSON::Any.new(hooks += 1); nil }
      options = {"customField" => json(%({"enabled": true}))}
      messages = [CrystalLLM::Message.new(role: "system", content: "Policy"), user("Count")]

      message = complete(provider, messages, provider_options: options, before_request: [hook])

      message.content.should eq("One two three")
      message.tool_calls.should be_empty
      sent = bodies(requests)
      sent.first["customField"].should eq(json(%({"enabled": true})))
      sent.first["systemInstruction"].should_not be_nil
      sent.skip(1).should eq(%w[first second].map { |token| with_token(sent.first, token) })
      hooks.should eq(1)
      options.has_key?("continuationToken").should be_false
    end
  end

  it "accounts for each hop, its cache reads, owner and thinking without counting output twice" do
    first = hop(reason: "CONTINUATION", token: "next", input: 20, output: 0, thinking: 8)
    first["usageMetadata"].as_h["cachedContentTokenCount"] = JSON::Any.new(5_i64)
    instrumenter = CaptureInstrumenter.new
    with_hops([reply(first), reply(hop("Answer", input: 30, output: 4, thinking: 2))], instrumenter) do |provider, _|
      owner = LongDecodeSpecOwner.new
      entries = [] of Entry

      message = CrystalLLM.with_owner(owner) { complete(provider, entries: entries) }

      message.tokens.input.should eq(45)
      message.tokens.output.should eq(14)
      message.tokens.thinking.should eq(10)
      message.tokens.cache_read.should eq(5)
      entries.map(&.status).should eq(%w[succeeded succeeded])
      usage = instrumenter.events.select { |name, _| name == "usage.crystal_llm" }
      usage.map { |_, payload| payload["owner"].as(LongDecodeSpecOwner) }.should eq([owner, owner])
      message.cost.total.should eq(entries.sum { |entry| entry.cost.total.not_nil! })
      message.crystal_llm_usage_entries.should eq(entries)
    end
  end

  it "returns every usage entry when called through the provider contract without a Chat recorder" do
    with_hops([reply(hop("One ", reason: "CONTINUATION", token: "next")), reply(hop("two"))]) do |provider, _|
      message = provider.complete([CrystalLLM::Message.new(role: "user", content: "Think")],
        tools: GeminiSpec.tools, temperature: nil, model: model, max_output_tokens: 262_144)

      message.crystal_llm_usage_entries.size.should eq(2)
      message.tokens.input.should eq(20)
      message.cost.total.should eq(message.crystal_llm_usage_entries.sum { |entry| entry.cost.total.not_nil! })
    end
  end

  it "keeps the unfinished answer when a later hop fails and resumes it on complete" do
    replies = [reply(hop("Partial ", reason: "CONTINUATION", token: "next")), FakeLLM::Reply.new(status: 503),
               reply(hop("answer"))]
    with_hops(replies) do |provider, requests|
      entries = [] of Entry
      progress = [] of CrystalLLM::Message

      expect_raises(CrystalLLM::ServiceUnavailableError) do
        complete(provider, entries: entries, progress: progress)
      end
      partial = progress.last
      partial.content.should eq("Partial ")
      partial.finish_reason.should be_nil
      partial.continuation.should eq(JSON::Any.new("next"))

      message = complete(provider, [user("Think"), partial], entries: entries)

      message.content.should eq("Partial answer")
      message.finish_reason.should eq("stop")
      message.continuation.should be_nil
      last = bodies(requests).last
      last["continuationToken"].should eq("next")
      last["contents"].as_a.map(&.["role"]).should eq(["user"])
      entries.map(&.status).should eq(%w[succeeded failed succeeded])
      message.crystal_llm_usage_entries.map(&.status).should eq(%w[succeeded succeeded])
      message.tokens.input.should eq(20)
    end
  end

  it "rejects a repeated token instead of requesting the same progress forever" do
    replies = [reply(hop("One", reason: "CONTINUATION", token: "same")),
               reply(hop("Two", reason: "CONTINUATION", token: "same"))]
    with_hops(replies) do |provider, requests|
      entries = [] of Entry

      error = expect_raises(CrystalLLM::Error, /continuation token/i) { complete(provider, entries: entries) }

      error.response.not_nil!.status.should eq(200)
      requests.size.should eq(2)
      entries.size.should eq(2)
    end
  end

  it "stops at the requested output limit even when the response carries a token" do
    with_hops([reply(hop("Limit", reason: "MAX_TOKENS", token: "unused"))]) do |provider, requests|
      message = complete(provider)

      message.content.should eq("Limit")
      message.finish_reason.should eq("max_tokens")
      requests.size.should eq(1)
    end
  end

  it "leaves ordinary single-hop responses unchanged" do
    with_hops([reply(hop("Answer"))]) do |provider, requests|
      message = complete(provider)

      message.content.should eq("Answer")
      message.raw_content.should be_nil
      requests.size.should eq(1)
      bodies(requests).first.as_h.has_key?("continuationToken").should be_false
    end
  end

  it "preserves separately signed output parts when replaying an assembled turn" do
    first = hop(reason: "CONTINUATION", token: "next", parts: %([{"text": "One", "thoughtSignature": "first-signature"}]))
    final = hop(parts: %([{"text": "Two", "thoughtSignature": "final-signature"}]))
    with_hops([reply(first), reply(final)]) do |provider, _|
      message = complete(provider)

      parts = render(provider, [user("Think"), message, user("Follow up")])["contents"][1]["parts"]

      parts.should eq(json(%([{"text": "One", "thoughtSignature": "first-signature"},
        {"text": "Two", "thoughtSignature": "final-signature"}])))
    end
  end

  it "streams all hops once with one final message" do
    with_hops([stream(hop("One ", reason: "CONTINUATION", token: "next")), stream(hop("two"))]) do |provider, requests|
      chunks = [] of CrystalLLM::Chunk

      message = complete(provider, on_chunk: ->(chunk : CrystalLLM::Chunk) { chunks << chunk; nil })

      chunks.compact_map(&.content).join.should eq("One two")
      message.content.should eq("One two")
      message.tokens.input.should eq(20)
      requests.map(&.resource).uniq.should eq(["/v1beta/models/gemini-2.5-flash:streamGenerateContent?alt=sse"])
      sent = bodies(requests)
      sent.last.should eq(with_token(sent.first, "next"))
    end
  end

  it "uses the last cumulative usage within each stream and sums across streams" do
    instrumenter = CaptureInstrumenter.new
    replies = [stream(hop("One", output: 1), hop(reason: "CONTINUATION", token: "next", output: 5)),
               stream(hop("Two", output: 1), hop(output: 3))]
    with_hops(replies, instrumenter) do |provider, _|
      message = complete(provider, on_chunk: ->(_chunk : CrystalLLM::Chunk) { nil })

      message.tokens.output.should eq(8)
      message.tokens.input.should eq(20)
      instrumenter.events.count { |name, _| name == "usage.crystal_llm" }.should eq(2)
    end
  end

  it "does not carry a checkpoint token into another normal stream" do
    with_hops([stream(hop("First", token: "checkpoint")), stream(hop("Second"))]) do |provider, requests|
      on_chunk = ->(_chunk : CrystalLLM::Chunk) { nil }
      first = complete(provider, [user("First")], on_chunk: on_chunk)

      message = complete(provider, [user("First"), first, user("Second")], on_chunk: on_chunk)

      first.continuation.should be_nil
      message.content.should eq("Second")
      bodies(requests).last.as_h.has_key?("continuationToken").should be_false
    end
  end

  # Upstream cancels through Chat; here the streaming callback raises the
  # error Chat's cancellation raises.
  it "does not request another hop after cancellation in a streaming callback" do
    with_hops([stream(hop("Partial", reason: "CONTINUATION", token: "next"))]) do |provider, requests|
      entries = [] of Entry
      on_chunk = ->(_chunk : CrystalLLM::Chunk) { raise CrystalLLM::CancelledError.new }

      expect_raises(CrystalLLM::CancelledError) { complete(provider, entries: entries, on_chunk: on_chunk) }

      requests.size.should eq(1)
      entries.first.cancelled?.should be_true
    end
  end

  it "keeps reasoning text and the last available signature across hops" do
    first = hop(reason: "CONTINUATION", token: "next",
      parts: %([{"text": "Think ", "thought": true}, {"text": "", "thoughtSignature": "signature"}]))
    final = hop(parts: %([{"text": "more", "thought": true}, {"text": "Answer"}]))
    with_hops([reply(first), reply(final)]) do |provider, _|
      message = complete(provider)

      message.thinking.not_nil!.text.should eq("Think more")
      message.thinking.not_nil!.signature.should eq("signature")
      message.content.should eq("Answer")
    end
  end

  it "keeps an entirely empty multi-hop answer empty" do
    with_hops([reply(hop(reason: "CONTINUATION", token: "next")), reply(hop)]) do |provider, _|
      message = complete(provider)

      message.content.should be_nil
      message.thinking.should be_nil
    end
  end

  it "retains server-executed parts from every hop for replay" do
    code = %({"executableCode": {"language": "PYTHON", "code": "print(1)"}})
    result = %({"codeExecutionResult": {"outcome": "OUTCOME_OK", "output": "1"}})
    with_hops([reply(hop(reason: "CONTINUATION", token: "next", parts: "[#{code}]")),
               reply(hop(parts: %([#{result}, {"text": "One"}])))]) do |provider, _|
      message = complete(provider)

      message.server_tool_calls.size.should eq(2)
      message.raw_content.should eq(json(%([#{code}, #{result}, {"text": "One"}])))
    end
  end

  it "preserves the final function call without executing it between hops" do
    call = %([{"functionCall": {"name": "dice_roll", "args": {}}, "thoughtSignature": "call-signature"}])
    with_hops([reply(hop("Planning", reason: "CONTINUATION", token: "next")), reply(hop(parts: call))]) do |provider, requests|
      message = complete(provider)

      message.content.should eq("Planning")
      message.tool_calls.values.map(&.name).should eq(["dice_roll"])
      message.tool_calls.values.first.thought_signature.should eq("call-signature")
      requests.size.should eq(2)
    end
  end

  [false, true].each do |streaming|
    context "with multipart grounding and streaming #{streaming}" do
      it "returns character offsets through the provider and a JSON round trip" do
        with_hops([reply(grounded_hop("前言。Ruby", "甲😀Ruby"), streaming)]) do |provider, _|
          chunks = [] of CrystalLLM::Chunk
          on_chunk = streaming ? ->(chunk : CrystalLLM::Chunk) { chunks << chunk; nil } : nil

          message = complete(provider, [user("Ground this")], on_chunk: on_chunk)

          chunks.compact_map(&.content).join.should eq(message.content) if streaming
          restored = CrystalLLM::Message.new(JSON.parse(message.to_h.to_json).as_h)
          [message, restored].each do |candidate|
            citation = candidate.citations.first
            candidate.content.should eq("前言。Ruby甲😀Ruby")
            [citation.start_index, citation.end_index].should eq([7, 13])
            cited_text(candidate, citation).should eq(citation.text)
          end
        end
      end

      it "shifts each hop after locating its part and resets parts on the next request" do
        bodies = [grounded_hop("前言。", "Ruby", reason: "CONTINUATION", token: "next"),
                  grounded_hop("次。", "😀Ruby"), grounded_hop("末。", "End")]
        with_hops(bodies.map { |body| reply(body, streaming) }) do |provider, _|
          chunks = [] of CrystalLLM::Chunk
          on_chunk = streaming ? ->(chunk : CrystalLLM::Chunk) { chunks << chunk; nil } : nil

          message = complete(provider, [user("Continue")], on_chunk: on_chunk)

          message.content.should eq("前言。Ruby次。😀Ruby")
          spans(message).should eq([[3, 7], [9, 14]])
          message.citations.each { |citation| cited_text(message, citation).should eq(citation.text) }
          chunks.compact_map(&.content).join.should eq(message.content) if streaming
          following = complete(provider, [user("Continue"), message, user("Again")], on_chunk: on_chunk)
          spans(following).should eq([[2, 5]])
        end
      end
    end
  end

  it "retains downloadable attachments from a later hop" do
    image = {inlineData: {mimeType: "image/png", data: Base64.strict_encode("image bytes")}}
    with_hops([reply(hop("Chart", reason: "CONTINUATION", token: "next")), reply(hop(parts: [image].to_json))]) do |provider, _|
      message = complete(provider)

      message.content.should eq("Chart")
      message.attachments.map(&.content).should eq(["image bytes"])
    end
  end

  it "offsets citation spans into the combined answer and preserves citations without spans" do
    first = hop("One ", reason: "CONTINUATION", token: "next")
    first["candidates"][0].as_h["groundingMetadata"] = json(
      %({"groundingChunks": [{"web": {"uri": "https://example.org", "title": "First source"}}]}))
    final = hop("Two")
    final["candidates"][0].as_h["groundingMetadata"] = json(%({
      "groundingChunks": [{"web": {"uri": "https://example.com", "title": "Source"}}],
      "groundingSupports": [{"segment": {"startIndex": 0, "endIndex": 3, "text": "Two"}, "groundingChunkIndices": [0]}]
    }))
    with_hops([reply(first), reply(final)]) do |provider, _|
      message = complete(provider)

      message.citations.first.start_index.should be_nil
      message.citations.first.url.should eq("https://example.org")
      citation = message.citations.last
      citation.url.should eq("https://example.com")
      [citation.start_index, citation.end_index].should eq([4, 7])
      citation.text.should eq("Two")
    end
  end

  it "retains completed-hop usage when a later streaming response fails" do
    failure = FakeLLM::Reply.new(body: %(event: error\ndata: {"error":{"code":503,"message":"unavailable"}}\n\n),
      content_type: "text/event-stream")
    with_hops([stream(hop("One", reason: "CONTINUATION", token: "next")), failure]) do |provider, requests|
      chunks = [] of CrystalLLM::Chunk
      entries = [] of Entry
      progress = [] of CrystalLLM::Message

      expect_raises(CrystalLLM::ServiceUnavailableError) do
        complete(provider, entries: entries, progress: progress,
          on_chunk: ->(chunk : CrystalLLM::Chunk) { chunks << chunk; nil })
      end

      chunks.compact_map(&.content).join.should eq("One")
      chunks.map(&.finish_reason).uniq.should eq([nil])
      entries.map(&.status).should eq(%w[succeeded failed])
      progress.last.continuation.should eq(JSON::Any.new("next"))
      requests.size.should eq(2)
    end
  end

  it "announces one message and reports each unfinished answer to the progress recorder" do
    first = hop(reason: "CONTINUATION", token: "first", parts: %([{"text": "One ", "thoughtSignature": "signature"}]))
    replies = [reply(first), reply(hop("two ", reason: "CONTINUATION", token: "second")), reply(hop("three"))]
    with_hops(replies) do |provider, _|
      progress = [] of CrystalLLM::Message

      message = complete(provider, progress: progress)

      progress.map { |partial| {partial.content, partial.continuation.try(&.as_s)} }
        .should eq([{"One ", "first"}, {"One two ", "second"}])
      progress.map(&.finish_reason).uniq.should eq([nil])
      progress.first.raw_content.should eq(json(%([{"text": "One ", "thoughtSignature": "signature"}])))
      message.raw_content.should be_nil
      message.thinking.not_nil!.signature.should eq("signature")
    end
  end

  # What Chat's recorder does once a chat is cancelled.
  it "does not request another hop after cancellation without streaming" do
    with_hops([reply(hop("Partial", reason: "CONTINUATION", token: "next"))]) do |provider, requests|
      partials = [] of CrystalLLM::Message
      recorder = CrystalLLM::Protocol::ProgressRecorder.new do |message|
        partials << message
        raise CrystalLLM::CancelledError.new
      end

      expect_raises(CrystalLLM::CancelledError) do
        provider.complete([user("Think")], tools: GeminiSpec.tools, temperature: nil, model: model,
          progress_recorder: recorder)
      end

      requests.size.should eq(1)
      partials.last.continuation.should eq(JSON::Any.new("next"))
    end
  end

  it "does not request another hop after a chat is cancelled" do
    GeminiSpec.with_base([reply(hop("Partial", reason: "CONTINUATION", token: "next"))]) do |base, requests|
      config = GeminiSpec.config("#{base}/v1beta")
      config.max_retries = 0
      CrystalLLM::Provider.register(:gemini, CrystalLLM::Providers::Gemini)
      chat = CrystalLLM::Context.new(config).chat(model: MODEL_ID, provider: "gemini")
      chat.before_message { chat.cancel; nil }

      expect_raises(CrystalLLM::CancelledError) { chat.ask("Think") }

      requests.size.should eq(1)
      chat.messages.last.continuation.should eq(JSON::Any.new("next"))
    end
  end

  it "numbers the chunks of all hops continuously in a chat" do
    with_chat([stream(hop("One ", reason: "CONTINUATION", token: "next")), stream(hop("two"))]) do |chat, _requests|
      chunks = [] of CrystalLLM::Chunk

      message = chat.ask("Think") { |chunk| chunks << chunk }

      chunks.map(&.index).should eq((0...chunks.size).to_a)
      chunks.size.should be > 1
      message.content.should eq("One two")
      chat.messages.map(&.role).should eq(%w[user assistant])
    end
  end

  it "does not fall back to another model once an answer is unfinished" do
    replies = [reply(hop("Partial", reason: "CONTINUATION", token: "next")), FakeLLM.json("{}", status: 503)]
    with_chat(replies) do |chat, requests|
      chat.with_fallbacks("gpt-5-nano")

      expect_raises(CrystalLLM::ServiceUnavailableError) { chat.ask("Think") }

      requests.size.should eq(2)
      chat.model.id.should eq(MODEL_ID)
      chat.messages.last.continuation.should eq(JSON::Any.new("next"))
    end
  end

  it "replays each signed part of a streamed answer once" do
    first = hop(reason: "CONTINUATION", token: "next", parts: %([{"text": "One", "thoughtSignature": "first"}]))
    final = hop(parts: %([{"text": "Two", "thoughtSignature": "second"}]))
    with_hops([stream(first), stream(final)]) do |provider, _|
      message = complete(provider, on_chunk: ->(_chunk : CrystalLLM::Chunk) { nil })

      message.raw_content.should eq(json(%([{"text": "One", "thoughtSignature": "first"},
        {"text": "Two", "thoughtSignature": "second"}])))
    end
  end

  context "with an unfinished answer in the transcript" do
    unfinished_by = ->(model_id : String) do
      entry = Entry.new(operation: "chat", provider: "gemini", model: model_id, status: "succeeded")
      CrystalLLM::Message.new(role: "assistant", content: "Partial", continuation: JSON::Any.new("next"),
        usage_entries: [entry])
    end

    it "continues it with the model that paused it" do
      payload = render(GeminiSpec.provider, [user("Think"), unfinished_by.call(MODEL_ID)])

      payload["continuationToken"].should eq("next")
      payload["contents"].as_a.size.should eq(1)
    end

    it "sends it as an ordinary answer to another model" do
      payload = render(GeminiSpec.provider, [user("Think"), unfinished_by.call("gemini-2.5-pro")])

      payload.as_h.has_key?("continuationToken").should be_false
      payload["contents"].as_a.last["parts"].should eq(json(%([{"text": "Partial"}])))
    end
  end
end
