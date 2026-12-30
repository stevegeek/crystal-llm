# ported from spec/ruby_llm/message_spec.rb @ ruby_llm 2.3.0. A spec provider
# stands in for the ones whose answers some examples parse.

require "./spec_helper"
require "./support/openai_provider"

# A provider whose answer is the text after the last blank line.
class SpecAnswerProvider < CrystalLLM::Provider
  def self.answer_text(message : CrystalLLM::Message) : String?
    message.content.try(&.split("\n\n").last)
  end
end

# A conversation, as a Chat is to its messages.
private class SpecConversation
  include CrystalLLM::Message::Conversation

  getter messages : Array(CrystalLLM::Message)

  def initialize(@messages : Array(CrystalLLM::Message))
    @messages.each { |message| message.conversation = self }
  end
end

private def priced_model : CrystalLLM::Model
  model_from(<<-JSON)
    {"id": "priced-model", "name": "Priced Model", "provider": "openai",
     "pricing": {"text_tokens": {"standard": {"input_per_million": 1.0, "output_per_million": 2.0}}}}
    JSON
end

# Makes *model* the only entry of the global registry.
private def register_model(model : CrystalLLM::Model) : Nil
  path = File.tempname("models", ".json")
  File.write(path, [model.to_h].to_json)
  CrystalLLM.models.load_from_json(path)
ensure
  File.delete?(path) if path
end

private def tool_call(id : String = "call_1", name : String = "weather") : CrystalLLM::ToolCall
  CrystalLLM::ToolCall.new(id: id, name: name)
end

private def round_trip(message : CrystalLLM::Message) : CrystalLLM::Message
  CrystalLLM::Message.new(JSON.parse(message.to_h.to_json).as_h)
end

private def succeeded_entry(model : CrystalLLM::Model, tokens : CrystalLLM::Tokens? = nil,
                            cost : CrystalLLM::Cost? = nil) : CrystalLLM::Accounting::Usage::Entry
  CrystalLLM::Accounting::Usage::Entry.new(operation: :chat, provider: model.provider, model: model.id,
    status: :succeeded, tokens: tokens, cost: cost)
end

# What OpenAI answers a question with these messages, each with its phase.
private def ask_openai(*items : {String, String}) : CrystalLLM::Message
  output = items.to_a.map do |phase, text|
    {type: "message", id: "msg_#{phase}", role: "assistant", status: "completed", phase: phase,
     content: [{type: "output_text", text: text, annotations: [] of String}]}
  end
  reply = FakeLLM.json({id: "resp_1", object: "response", status: "completed", model: "gpt-5.2", output: output,
                        usage: {input_tokens: 5, output_tokens: 20, total_tokens: 25}})
  CrystalLLM::Provider.register :openai, CrystalLLM::Providers::OpenAI
  OpenAISpec.with_base([reply]) do |base|
    context = CrystalLLM.context do |config|
      config.openai_api_key = "test"
      config.openai_api_base = "#{base}/v1"
    end
    return context.chat(model: "gpt-5.2", provider: :openai, assume_model_exists: true)
      .with_schema(type: "object", properties: {total: {type: "number"}}, required: ["total"], additionalProperties: false)
      .ask("What is the total?")
  end
  raise "unreachable"
end

private IMAGE_PATH = File.expand_path("fixtures/ruby.png", __DIR__)

describe CrystalLLM::Message do
  describe "#role" do
    it "takes a String or a Symbol" do
      CrystalLLM::Message.new(role: :user, content: "a").role.should eq("user")
      CrystalLLM::Message.new(role: "assistant", content: "a").role.should eq("assistant")
      CrystalLLM::Message::ROLES.should eq(%w[system user assistant tool])
    end

    it "raises InvalidRoleError for an unknown role" do
      expect_raises(CrystalLLM::InvalidRoleError, "Expected role to be one of: system, user, assistant, tool") do
        CrystalLLM::Message.new(role: "wizard", content: "a")
      end
    end
  end

  describe "#tool_calls" do
    it "keys an Array of tool calls by ID" do
      call = tool_call
      other = tool_call("call_0", "time")
      message = CrystalLLM::Message.new(role: :assistant, content: nil, tool_calls: [call, other])

      message.tool_calls.should eq({"call_1" => call, "call_0" => other})
      message.tool_calls.map(&.name).should eq(%w[weather time])
    end

    it "keeps an Array of calls that have no CrystalLLM ID yet" do
      call = CrystalLLM::ToolCall.new(provider_call_id: "provider_1", name: "weather")
      other = CrystalLLM::ToolCall.new(provider_call_id: "provider_2", name: "time")
      message = CrystalLLM::Message.new(role: :assistant, content: nil, tool_calls: [call, other])

      message.tool_calls.to_a.should eq([call, other])
    end

    it "keeps the Array that selecting from tool calls returns" do
      call = tool_call
      other = tool_call("call_0", "time")
      message = CrystalLLM::Message.new(role: :assistant, content: nil,
        tool_calls: {"call_1" => call, "call_0" => other})
      kept = message.tool_calls.select { |selected| selected.name == "time" }

      CrystalLLM::Message.new(role: :assistant, content: nil, tool_calls: kept).tool_calls
        .should eq({"call_0" => other})
    end

    it "is an empty collection on a message without calls" do
      message = CrystalLLM::Message.new(role: :assistant, content: "Hello")

      message.tool_calls.should be_a(CrystalLLM::ToolCall::Collection)
      message.tool_calls.empty?.should be_true
      message.tool_call?.should be_false
      message.to_h.has_key?("tool_calls").should be_false
    end

    it "keeps the order the calls came in and reads them by ID" do
      call = tool_call
      other = tool_call("call_0", "time")
      message = CrystalLLM::Message.new(role: :assistant, content: nil,
        tool_calls: {"call_1" => call, "call_0" => other})

      message.tool_calls.map(&.name).should eq(%w[weather time])
      message.tool_calls["call_0"].should be(other)
      message.tool_calls.should eq({"call_1" => call, "call_0" => other})
    end

    it "keeps a collection it is given" do
      collection = CrystalLLM::ToolCall::Collection.new({"call_1" => tool_call})

      CrystalLLM::Message.new(role: :assistant, content: nil, tool_calls: collection).tool_calls.should be(collection)
    end

    it "survives a round trip through to_h" do
      call = tool_call
      message = CrystalLLM::Message.new(role: :assistant, content: "", tool_calls: {"call_1" => call})
      rebuilt = CrystalLLM::Message.new(message.to_h)

      message.to_h["tool_calls"].should eq(JSON::Any.new({"call_1" => JSON::Any.new(call.to_h)}))
      rebuilt.tool_calls.first.id.should eq("call_1")
      rebuilt.tool_calls.first.name.should eq("weather")
    end

    it "stays a collection through internal copies" do
      call = tool_call
      message = CrystalLLM::Message.new(role: :assistant, content: "", tool_calls: {"call_1" => call})

      message.with_tool_calls({"call_1" => call}).tool_calls.should be_a(CrystalLLM::ToolCall::Collection)
      message.without_native_content.tool_calls.should be_a(CrystalLLM::ToolCall::Collection)
      message.tool_calls.first.should be(call)
    end

    it "rejects stored tool calls that are not keyed by ID" do
      expect_raises(ArgumentError, /must be keyed by ID/) do
        CrystalLLM::Message.new(json_hash(%({"role": "assistant", "content": "", "tool_calls": ["call_1"]})))
      end
    end
  end

  describe "#content" do
    it "normalizes nil content to empty string for assistant tool-call messages" do
      message = CrystalLLM::Message.new(role: :assistant, content: nil, tool_calls: {"call_1" => tool_call})

      message.content.should eq("")
    end

    it "keeps nil content for messages without tool calls" do
      message = CrystalLLM::Message.new(role: :assistant, content: nil, tool_calls: nil)

      message.content.should be_nil
    end

    it "rejects non-string content" do
      expect_raises(ArgumentError, /content must be a String/) do
        CrystalLLM::Message.new(json_hash(%({"role": "assistant", "content": {"name": "Alice"}})))
      end
    end

    it "requires a role" do
      expect_raises(KeyError) { CrystalLLM::Message.new(json_hash(%({"content": "Hi"}))) }
    end
  end

  describe "#parsed" do
    it "parses JSON content" do
      message = CrystalLLM::Message.new(role: :assistant, content: %({"name":"Alice","age":30}))

      message.parsed.should eq(JSON.parse(%({"name": "Alice", "age": 30})))
      message.parsed.should eq(message.parsed)
    end

    it "returns nil for nil content" do
      CrystalLLM::Message.new(role: :assistant, content: nil).parsed.should be_nil
    end

    it "raises for non-JSON content" do
      message = CrystalLLM::Message.new(role: :assistant, content: "plain text")

      expect_raises(JSON::ParseException) { message.parsed }
    end

    it "returns nil for a tool-call turn without text" do
      message = CrystalLLM::Message.new(role: :assistant, content: nil, tool_calls: {"call_1" => tool_call})

      message.parsed.should be_nil
    end
  end

  describe "#parsed with commentary before the final answer" do
    before_each { CrystalLLM::Provider.register :spec_answer, SpecAnswerProvider }

    it "parses only the answer its provider reads, once the provider marked parts of the turn" do
      model = model_from(%({"id": "answering", "provider": "spec_answer"}))
      message = CrystalLLM::Message.new(role: :assistant, phase: "final_answer",
        content: "We read the total from the invoice.\n\n{\"total\":12.1}",
        usage_entries: [succeeded_entry(model)])

      message.parsed.should eq(JSON.parse(%({"total": 12.1})))
    end

    it "parses only the final answer of a message rebuilt from to_h" do
      message = CrystalLLM::Message.new(role: :assistant, phase: "final_answer", provider: "spec_answer",
        content: "We read the total from the invoice.\n\n{\"total\":12.1}")

      round_trip(message).parsed.should eq(JSON.parse(%({"total": 12.1})))
    end

    it "parses only the final answer of an OpenAI response, and after a JSON round trip" do
      message = ask_openai({"commentary", "We read the total from the invoice."}, {"final_answer", %({"total":12.1})})

      message.content.should eq("We read the total from the invoice.\n\n{\"total\":12.1}")
      message.parsed.should eq(JSON.parse(%({"total": 12.1})))
      round_trip(message).parsed.should eq(JSON.parse(%({"total": 12.1})))
    end

    it "parses nothing from a turn that is only commentary" do
      ask_openai({"commentary", "We read the total from the invoice."}).parsed.should be_nil
    end

    it "parses the whole content when the provider marked nothing" do
      model = model_from(%({"id": "answering", "provider": "spec_answer"}))
      message = CrystalLLM::Message.new(role: :assistant, content: "[1]\n\n[2]", usage_entries: [succeeded_entry(model)])

      expect_raises(JSON::ParseException) { message.parsed }
    end

    it "parses the whole content when no attempt names a provider" do
      message = CrystalLLM::Message.new(role: :assistant, content: %({"total":12.1}), phase: "final_answer",
        raw_content: JSON.parse("[]"))

      message.parsed.should eq(JSON.parse(%({"total": 12.1})))
    end
  end

  describe "#background?" do
    it "is true for the first result of a background tool call only" do
      first = CrystalLLM::Message.new(role: :tool, content: "Started.", tool_call_id: "call_1",
        finish_reason: :background)
      final = CrystalLLM::Message.new(role: :tool, content: "Done.", tool_call_id: "call_1")

      first.background?.should be_true
      final.background?.should be_false
    end
  end

  describe "#tool_error_message" do
    it "returns the error of a failed tool result" do
      message = CrystalLLM::Message.new(role: :tool, content: %({"error":"Display locked"}), tool_call_id: "call_1")

      message.tool_error_message.should eq("Display locked")
    end

    it "returns nil for successful, plain-text, and non-object tool results" do
      results = [%({"status":"ok"}), "Screen captured", %(["error"])].map do |content|
        CrystalLLM::Message.new(role: :tool, content: content, tool_call_id: "call_1").tool_error_message
      end

      results.should eq([nil, nil, nil])
    end

    it "returns an error that is not text as its JSON" do
      message = CrystalLLM::Message.new(role: :tool, content: %({"error":{"code":7}}), tool_call_id: "call_1")

      message.tool_error_message.should eq(%({"code":7}))
    end

    it "returns nil for a message that is not a tool result" do
      message = CrystalLLM::Message.new(role: :assistant, content: %({"error":"quoted by the model"}))

      message.tool_error_message.should be_nil
    end
  end

  describe ".new from #to_h attributes" do
    it "restores earlier provider ID keys while serializing the current names" do
      message = CrystalLLM::Message.new(json_hash(<<-JSON))
        {"role": "assistant", "content": "",
         "tool_calls": {"invocation_1": {"id": "invocation_1", "provider_id": "call_1", "name": "lookup"}}}
        JSON
      result = CrystalLLM::Message.new(role: :tool, content: "Done", tool_call_id: "invocation_1",
        provider_tool_call_id: "call_1")

      message.tool_calls.fetch("invocation_1").id.should eq("invocation_1")
      message.tool_calls.fetch("invocation_1").provider_call_id.should eq("call_1")
      result.tool_call_id.should eq("invocation_1")
      result.provider_call_id.should eq("call_1")
      stored = message.to_h["tool_calls"]["invocation_1"].as_h
      stored["provider_call_id"].should eq(JSON::Any.new("call_1"))
      stored.has_key?("provider_id").should be_false
      result.to_h["provider_call_id"].should eq(JSON::Any.new("call_1"))
      result.to_h.has_key?("provider_tool_call_id").should be_false
    end

    it "uses the key of a stored tool call that carries no id" do
      message = CrystalLLM::Message.new(json_hash(
        %({"role": "assistant", "content": "", "tool_calls": {"call_9": {"name": "lookup"}}})
      ))

      message.tool_calls.fetch("call_9").id.should eq("call_9")
      message.tool_calls.fetch("call_9").arguments.should be_empty
    end

    it "preserves a remote approval through JSON serialization" do
      call = CrystalLLM::ToolCall.new(id: "approval_1", name: "search", arguments: json_hash(%({"query": "Crystal"})),
        remote: true)
      original = CrystalLLM::Message.new(role: :assistant, content: "", tool_calls: {"approval_1" => call})

      rebuilt = round_trip(original)

      restored = rebuilt.tool_calls.fetch("approval_1")
      restored.id.should eq("approval_1")
      restored.remote?.should be_true
      restored.arguments.should eq(json_hash(%({"query": "Crystal"})))
      rebuilt.to_h.should eq(original.to_h)
    end

    it "preserves signature-only thinking through a Hash and a JSON round trip" do
      original = CrystalLLM::Message.new(role: :assistant, content: "Done.",
        thinking: CrystalLLM::Thinking.new(signature: "opaque-signature"))

      [CrystalLLM::Message.new(original.to_h), round_trip(original)].each do |rebuilt|
        rebuilt.thinking.not_nil!.text.should be_nil
        rebuilt.thinking.not_nil!.signature.should eq("opaque-signature")
        rebuilt.to_h.should eq(original.to_h)
      end
    end

    it "preserves an empty thinking text with its signature" do
      original = CrystalLLM::Message.new(role: :assistant, content: "Done.",
        thinking: CrystalLLM::Thinking.new(text: "", signature: "opaque-signature"))

      thinking = CrystalLLM::Message.new(original.to_h).thinking.not_nil!
      thinking.text.should eq("")
      thinking.signature.should eq("opaque-signature")
    end

    it "preserves thinking text without a signature" do
      original = CrystalLLM::Message.new(role: :assistant, content: "Done.",
        thinking: CrystalLLM::Thinking.new(text: "Checking."))

      thinking = CrystalLLM::Message.new(original.to_h).thinking.not_nil!
      thinking.text.should eq("Checking.")
      thinking.signature.should be_nil
    end

    it "rebuilds tool calls, thinking, and citations as value objects" do
      original = CrystalLLM::Message.new(
        role: :assistant,
        content: "Berlin is sunny.",
        tool_calls: {
          "call_1" => CrystalLLM::ToolCall.new(id: "call_1", name: "weather", arguments: json_hash(%({"city": "Berlin"}))),
        },
        thinking: CrystalLLM::Thinking.new(text: "Check the forecast.", signature: "sig"),
        citations: [CrystalLLM::Citation.new(url: "https://example.com", title: "Forecast")],
        server_tool_calls: [CrystalLLM::ServerToolCall.new(type: "web_search", raw: json_hash(%({"query": "Berlin"})))],
        finish_reason: "stop"
      )

      rebuilt = CrystalLLM::Message.new(original.to_h)

      rebuilt.tool_calls["call_1"].should be_a(CrystalLLM::ToolCall)
      rebuilt.thinking.should be_a(CrystalLLM::Thinking)
      rebuilt.citations.first.should eq(original.citations.first)
      rebuilt.server_tool_calls.first.type.should eq("web_search")
      rebuilt.to_h.should eq(original.to_h)
    end

    it "takes a single citation, server tool call, or content filter as a list of one" do
      message = CrystalLLM::Message.new(
        role: :assistant, content: "Done.",
        citations: CrystalLLM::Citation.new(url: "https://example.com"),
        server_tool_calls: json_hash(%({"type": "web_search", "raw": {"q": "x"}})),
        content_filters: JSON.parse(%([{"source": "completion", "category": "hate", "filtered": true}]))
      )

      message.citations.map(&.url).should eq(["https://example.com"])
      message.server_tool_calls.map(&.type).should eq(["web_search"])
      message.content_filters.map(&.category).should eq(["hate"])
    end

    it "keeps the native parts of a turn through a round trip" do
      original = CrystalLLM::Message.new(role: :assistant, content: "Done.", model: "some-model", provider: :openai,
        raw_content: JSON.parse(%([{"type": "output_text", "text": "Done."}])),
        raw_reasoning: JSON.parse(%({"encrypted": "abc"})), phase: "final_answer",
        continuation: JSON.parse(%({"id": "resp_1"})), cache_until_here: true, cache_ttl: "1h",
        cache_write_tokens: 10, cache_write_tokens_by_ttl: {"1h" => 10}, server_tool_use: {"web_search_requests" => 2},
        cache_read_tokens: 3, thinking_tokens: 4)

      rebuilt = round_trip(original)

      rebuilt.raw_content.should eq(original.raw_content)
      rebuilt.raw_reasoning.should eq(original.raw_reasoning)
      rebuilt.phase.should eq("final_answer")
      rebuilt.continuation.should eq(original.continuation)
      rebuilt.model.should eq("some-model")
      rebuilt.provider.should eq("openai")
      rebuilt.cache_until_here?.should be_true
      rebuilt.cache_ttl.should eq("1h")
      rebuilt.tokens.cache_write_by_ttl.should eq({"1h" => 10})
      rebuilt.tokens.server_tool_use.should eq({"web_search_requests" => 2})
      rebuilt.to_h.should eq(original.to_h)
    end

    context "with attachments" do
      it "rebuilds attachments as usable value objects" do
        original = CrystalLLM::Message.new(role: :user, content: "Look",
          attachments: [CrystalLLM::Attachment.new(IMAGE_PATH, filename: "custom.png", resolution: :high)])

        rebuilt = CrystalLLM::Message.new(original.to_h)

        rebuilt.attachments.size.should eq(1)
        attachment = rebuilt.attachments.first
        attachment.filename.should eq("custom.png")
        attachment.mime_type.should eq("image/png")
        attachment.resolution.should eq("high")
        attachment.content.should eq(File.read(IMAGE_PATH))
        rebuilt.to_h.should eq(original.to_h)
      end

      it "rebuilds attachments through JSON serialization" do
        original = CrystalLLM::Message.new(role: :user, content: "Look",
          attachments: [CrystalLLM::Attachment.new(IMAGE_PATH, filename: "custom.png", resolution: :high)])

        round_trip(original).to_h.should eq(original.to_h)
      end
    end
  end

  describe "#thinking" do
    it "builds thinking from a signature without text" do
      message = CrystalLLM::Message.new(role: :assistant, content: "Done.", thinking_signature: "opaque-signature")

      message.thinking.not_nil!.text.should be_nil
      message.thinking.not_nil!.signature.should eq("opaque-signature")
    end

    [nil, ""].each do |signature|
      it "keeps thinking absent when its text is nil and its signature is #{signature.inspect}" do
        message = CrystalLLM::Message.new(role: :assistant, content: "Done.", thinking: nil,
          thinking_signature: signature)

        message.thinking.should be_nil
      end
    end

    it "builds thinking from text and a signature" do
      message = CrystalLLM::Message.new(role: :assistant, content: "Done.", thinking: "Checking.",
        thinking_signature: "sig")

      message.thinking.not_nil!.text.should eq("Checking.")
      message.thinking.not_nil!.signature.should eq("sig")
    end

    it "keeps an existing thinking object and its signature" do
      thinking = CrystalLLM::Thinking.new(signature: "original-signature")
      message = CrystalLLM::Message.new(role: :assistant, content: "Done.", thinking: thinking,
        thinking_signature: "other-signature")

      message.thinking.should be(thinking)
      message.thinking.not_nil!.signature.should eq("original-signature")
    end

    it "keeps the signature supplied inside a thinking Hash" do
      message = CrystalLLM::Message.new(role: :assistant, content: "Done.",
        thinking: json_hash(%({"signature": "original-signature"})), thinking_signature: "other-signature")

      message.thinking.not_nil!.text.should be_nil
      message.thinking.not_nil!.signature.should eq("original-signature")
    end
  end

  describe "#attachments" do
    it "defaults to an empty array" do
      CrystalLLM::Message.new(role: :user, content: "hello").attachments.should be_empty
    end

    it "wraps a single source" do
      message = CrystalLLM::Message.new(role: :user, content: "look", attachments: IMAGE_PATH)

      message.attachments.map(&.filename).should eq(["ruby.png"])
    end

    it "wraps grouped sources and skips blanks" do
      message = CrystalLLM::Message.new(role: :user, content: "look", attachments: {image: [IMAGE_PATH, nil, ""]})
      hashed = CrystalLLM::Message.new(role: :user, content: "look", attachments: {"image" => [IMAGE_PATH, "  "]})

      message.attachments.map(&.filename).should eq(["ruby.png"])
      hashed.attachments.map(&.filename).should eq(["ruby.png"])
    end

    it "appears in to_h only when present" do
      with_files = CrystalLLM::Message.new(role: :user, content: "look", attachments: IMAGE_PATH)
      without_files = CrystalLLM::Message.new(role: :user, content: "look")

      with_files.to_h["attachments"].as_a.size.should eq(1)
      without_files.to_h.has_key?("attachments").should be_false
    end

    it "gives its configuration to the attachments it wraps" do
      config = CrystalLLM::Configuration.new
      message = CrystalLLM::Message.new(role: :user, content: "look", attachments: IMAGE_PATH, config: config)

      message.attachments.first.config.should be(config)
      message.with_attachments([IMAGE_PATH, IMAGE_PATH]).attachments.map(&.config).should eq([config, config])
    end
  end

  describe "#with" do
    it "returns a copy with new content, leaving the message alone" do
      message = CrystalLLM::Message.new(role: :user, content: "secret", attachments: IMAGE_PATH)
      copy = message.with(content: "[left out]")

      copy.content.should eq("[left out]")
      copy.attachments.size.should eq(1)
      message.content.should eq("secret")
      message.with.should be(message)
    end

    it "returns a copy with new attachments" do
      message = CrystalLLM::Message.new(role: :user, content: "look", attachments: IMAGE_PATH)

      message.with(attachments: nil).attachments.should be_empty
      message.with(content: "see", attachments: [IMAGE_PATH, IMAGE_PATH]).attachments.size.should eq(2)
      message.attachments.size.should eq(1)
    end

    it "drops what held the old text of an assistant message" do
      call = CrystalLLM::ToolCall.new(id: "call_1", name: "weather", thought_signature: "sig")
      message = CrystalLLM::Message.new(
        role: :assistant, content: %({"a":1}), tool_calls: {"call_1" => call},
        thinking: CrystalLLM::Thinking.new(text: "Hm.", signature: "sig"),
        citations: [CrystalLLM::Citation.new(url: "https://example.com")],
        server_tool_calls: [CrystalLLM::ServerToolCall.new(type: "web_search", raw: json_hash(%({"q": "x"})))],
        raw: json_hash(%({"id": "resp_1"})), raw_content: JSON.parse("[]"), raw_reasoning: JSON.parse("{}"),
        phase: "final_answer", continuation: JSON.parse(%({"id": "resp_1"}))
      )
      message.parsed

      copy = message.with(content: nil)

      copy.content.should eq("")
      copy.parsed.should be_nil
      copy.thinking.should be_nil
      copy.citations.should be_empty
      copy.server_tool_calls.should be_empty
      copy.raw.should be_nil
      copy.raw_content.should be_nil
      copy.raw_reasoning.should be_nil
      copy.phase.should be_nil
      copy.continuation.should be_nil
      copy.tool_calls.fetch("call_1").thought_signature.should be_nil
      call.thought_signature.should eq("sig")
      message.thinking.should_not be_nil
      message.raw.should eq(json_hash(%({"id": "resp_1"})))
    end

    it "keeps the rest of a message that is not the assistant's" do
      message = CrystalLLM::Message.new(role: :tool, content: "sunny", tool_call_id: "call_1")

      message.with_content("[left out]").tool_call_id.should eq("call_1")
      message.with_tool_call_id("call_2").tool_call_id.should eq("call_2")
      message.tool_call_id.should eq("call_1")
    end
  end

  describe "#without_native_content" do
    it "can keep replacement native content" do
      message = CrystalLLM::Message.new(role: :assistant, content: "Hi", raw_content: JSON.parse("[1]"))

      message.without_native_content(raw_content: JSON.parse("[2]")).raw_content.should eq(JSON.parse("[2]"))
      message.raw_content.should eq(JSON.parse("[1]"))
    end
  end

  describe "#cache_until_here" do
    it "marks the message as a cache boundary" do
      message = CrystalLLM::Message.new(role: :user, content: "hello")

      message.cache_until_here?.should be_false
      message.cache_until_here.should be(message)
      message.cache_until_here?.should be_true
      message.cache_ttl.should be_nil
    end

    it "can be initialized as a cache boundary" do
      message = CrystalLLM::Message.new(role: :user, content: "hello", cache_until_here: true)

      message.cache_until_here?.should be_true
    end

    it "gives the boundary a lifetime of its own" do
      message = CrystalLLM::Message.new(role: :user, content: "hello")

      message.cache_until_here(ttl: "1h").cache_ttl.should eq("1h")
      message.cache_until_here(ttl: 300).cache_ttl.should eq(300)
      message.to_h["cache_ttl"].should eq(JSON::Any.new(300_i64))
      message.cache_until_here(ttl: 1.hour).cache_ttl.should eq(1.hour)
      message.to_h["cache_ttl"].should eq(JSON::Any.new(3600_i64))
      round_trip(message).cache_ttl.should eq(3600)
    end

    it "takes a lifetime only with a boundary" do
      CrystalLLM::Message.new(role: :user, content: "hello", cache_ttl: "1h").cache_ttl.should be_nil
      CrystalLLM::Message.new(role: :user, content: "hello", cache_until_here: true, cache_ttl: "1h")
        .cache_ttl.should eq("1h")
    end
  end

  describe ".cache_boundary_options" do
    it "reads true as a boundary with the chat's lifetime" do
      CrystalLLM::Message.cache_boundary_options(true).should eq({ttl: nil})
      CrystalLLM::Message.cache_boundary_options(NamedTuple.new).should eq({ttl: nil})
    end

    it "reads a ttl" do
      CrystalLLM::Message.cache_boundary_options({ttl: "1h"}).should eq({ttl: "1h"})
      CrystalLLM::Message.cache_boundary_options({ttl: 60}).should eq({ttl: 60_i64})
      CrystalLLM::Message.cache_boundary_options(json_hash(%({"ttl": "5m"}))).should eq({ttl: "5m"})
      CrystalLLM::Message.new(role: :user, content: "a")
        .cache_until_here(**CrystalLLM::Message.cache_boundary_options({ttl: "1h"})).cache_ttl.should eq("1h")
    end

    it "rejects anything else" do
      expect_raises(ArgumentError, /cache_until_here accepts true, false, or ttl:/) do
        CrystalLLM::Message.cache_boundary_options(false)
      end
      expect_raises(ArgumentError, /cache_until_here accepts true, false, or ttl:/) do
        CrystalLLM::Message.cache_boundary_options({ttl: "1h", scope: "all"})
      end
      expect_raises(ArgumentError, /cache_until_here accepts true, false, or ttl:/) do
        CrystalLLM::Message.cache_boundary_options(json_hash(%({"scope": "all"})))
      end
    end
  end

  describe "#cost" do
    it "preserves an explicitly unknown cost with zero usage through serialization" do
      message = CrystalLLM::Message.new(role: :assistant, content: "Report", input_tokens: 0, output_tokens: 0,
        cost: CrystalLLM::Cost.from_h({} of String => JSON::Any))

      message.cost.total.should be_nil
      message.to_h["cost"].should eq(JSON::Any.new({} of String => JSON::Any))
      CrystalLLM::Message.new(message.to_h).cost.total.should be_nil
    end

    it "preserves a supplied cost while allowing explicit model repricing" do
      message = CrystalLLM::Message.new(role: :assistant, content: "Report", input_tokens: 1_000,
        output_tokens: 2_000, cost: CrystalLLM::Cost.from_h({total: 0.02}))

      message.cost.total.should eq(0.02)
      CrystalLLM::Message.new(message.to_h).cost.total.should eq(0.02)
      message.cost(model: priced_model).total.should eq(0.005)
    end

    it "reprices tokens that carry a provider-reported cost when given a model" do
      message = CrystalLLM::Message.new(role: :assistant, content: "Report", input_tokens: 1_000,
        output_tokens: 2_000, reported_cost: 0.015)

      message.cost.total.should eq(0.015)
      message.cost(model: priced_model).total.should eq(0.005)
      message.cost(model: priced_model).input.should eq(0.001)
      message.cost(model: priced_model).output.should eq(0.004)
      message.tokens.reported_cost.should eq(0.015)
    end

    it "reprices attempts that reported their cost when given a model" do
      model = priced_model
      entry = succeeded_entry(model, CrystalLLM::Tokens.new(input: 1_000, output: 2_000, reported_cost: 0.015))
      message = CrystalLLM::Message.new(role: :assistant, content: "Report", usage_entries: [entry])

      message.cost.total.should eq(0.015)
      message.cost(model: model).total.should eq(0.005)
      entry.message.should be(message)
    end

    it "uses actual attempt accounting before a supplied cost" do
      model = priced_model
      entry = succeeded_entry(model, CrystalLLM::Tokens.new(input: 1_000, output: 2_000),
        CrystalLLM::Cost.from_h({total: 0.03}))
      message = CrystalLLM::Message.new(role: :assistant, content: "Report", cost: json_hash(%({"total": 0.02})),
        usage_entries: [entry])

      message.cost.total.should eq(0.03)
      CrystalLLM::Message.new(message.to_h).cost.total.should eq(0.03)
      message.cost(model: model).total.should eq(0.005)
    end

    it "preserves the provider-reported cost through a JSON round trip" do
      register_model(priced_model)
      message = CrystalLLM::Message.new(role: :assistant, content: "Report", model: "priced-model",
        input_tokens: 1_000, output_tokens: 2_000, reported_cost: 0.015)

      rebuilt = round_trip(message)

      message.to_h["reported_cost"].should eq(JSON::Any.new(0.015))
      rebuilt.cost.total.should eq(0.015)
      rebuilt.to_h.should eq(message.to_h)
    end

    it "serializes the cost each attempt reported" do
      model = priced_model
      entries = [0.01, 0.02].map do |reported|
        succeeded_entry(model, CrystalLLM::Tokens.new(input: 1_000, output: 2_000, reported_cost: reported))
      end
      message = CrystalLLM::Message.new(role: :assistant, content: "Report", usage_entries: entries)

      message.to_h["reported_cost"].should eq(JSON::Any.new(0.03))
      CrystalLLM::Message.new(message.to_h).cost.total.should eq(0.03)
    end

    it "omits a reported cost the provider did not send" do
      message = CrystalLLM::Message.new(role: :assistant, content: "Hello", input_tokens: 1_000)

      message.to_h.has_key?("reported_cost").should be_false
    end

    it "calculates cost from the supplied model" do
      message = CrystalLLM::Message.new(role: :assistant, content: "Hello", input_tokens: 1_000,
        output_tokens: 2_000)

      message.cost(model: priced_model).total.should eq(0.005)
      message.cost(model: priced_model).input.should eq(0.001)
      message.cost(model: priced_model).output.should eq(0.004)
      message.to_h.has_key?("cost").should be_false
    end

    it "uses the message model for cost lookup" do
      register_model(priced_model)
      message = CrystalLLM::Message.new(role: :assistant, content: "Hello", input_tokens: 1_000,
        output_tokens: 2_000, model: "priced-model")

      message.cost.total.should eq(0.005)
    end

    it "returns nil when the message model cannot be found" do
      message = CrystalLLM::Message.new(role: :assistant, content: "Hello", input_tokens: 1_000,
        model: "missing-model")

      message.cost.total.should be_nil
    end
  end

  describe "#tokens" do
    it "always returns token and cost value objects" do
      message = CrystalLLM::Message.new(role: :user, content: "Hello")

      message.tokens.to_h.should be_empty
      message.cost.total.should be_nil
    end

    it "exposes every bucket through the token value only" do
      message = CrystalLLM::Message.new(role: :assistant, content: "Hello", input_tokens: 10, output_tokens: 4,
        cache_read_tokens: 42, cache_write_tokens: 7, thinking_tokens: 2)

      message.tokens.input.should eq(10)
      message.tokens.output.should eq(4)
      message.tokens.cache_read.should eq(42)
      message.tokens.cache_write.should eq(7)
      message.tokens.thinking.should eq(2)
      message.responds_to?(:input_tokens).should be_false
      message.responds_to?(:usage).should be_false
    end

    it "keeps a Tokens it is given" do
      tokens = CrystalLLM::Tokens.new(input: 3)

      CrystalLLM::Message.new(role: :assistant, content: "Hi", tokens: tokens, input_tokens: 9).tokens.should be(tokens)
    end

    it "aggregates the attempts that produced the message" do
      model = priced_model
      entries = [1, 2].map { |count| succeeded_entry(model, CrystalLLM::Tokens.new(input: count, output: 10)) }
      message = CrystalLLM::Message.new(role: :assistant, content: "Hi", input_tokens: 99, usage_entries: entries)

      message.tokens.input.should eq(3)
      message.tokens.output.should eq(20)
    end
  end

  describe "#provider" do
    it "is the one given, or that of the last successful attempt" do
      model = priced_model
      failed = CrystalLLM::Accounting::Usage::Entry.new(operation: :chat, provider: "other", model: "m",
        status: :failed)
      attempted = CrystalLLM::Message.new(role: :assistant, content: "Hi",
        usage_entries: [succeeded_entry(model), failed])

      attempted.provider.should eq("openai")
      CrystalLLM::Message.new(role: :assistant, content: "Hi", provider: :anthropic).provider.should eq("anthropic")
      CrystalLLM::Message.new(role: :user, content: "Hi").provider.should be_nil
    end
  end

  describe "#stood_in" do
    it "marks the message as the work of a fallback model" do
      message = CrystalLLM::Message.new(role: :assistant, content: "Hi")

      message.stood_in?.should be_false
      message.stood_in(model: "fallback-model", provider: :anthropic).should be(message)
      message.stood_in?.should be_true
      message.model.should eq("fallback-model")
      message.provider.should eq("anthropic")
    end

    it "keeps the model the message already names" do
      message = CrystalLLM::Message.new(role: :assistant, content: "Hi", model: "answering-model")

      message.stood_in(model: "fallback-model", provider: "anthropic").model.should eq("answering-model")
    end
  end

  describe "#model_info" do
    it "does not substitute another provider when the recorded model is missing" do
      register_model(priced_model)
      entry = CrystalLLM::Accounting::Usage::Entry.new(operation: :chat, provider: "custom", model: "priced-model",
        status: :succeeded)
      message = CrystalLLM::Message.new(role: :assistant, content: "ok", model: "priced-model",
        usage_entries: [entry])

      message.model_info.should be_nil
    end

    it "finds the model of the last successful attempt" do
      model = priced_model
      register_model(model)
      message = CrystalLLM::Message.new(role: :assistant, content: "ok", usage_entries: [succeeded_entry(model)])

      message.model_info.not_nil!.id.should eq("priced-model")
    end

    it "finds the model of the provider a rebuilt message names" do
      message = CrystalLLM::Message.new(role: :assistant, content: "ok", model: "mistral-medium-3", provider: "vertexai")

      found = round_trip(message).model_info.not_nil!
      found.should eq(CrystalLLM.models.find("mistral-medium-3", provider: :vertexai))
      found.provider.should eq("vertexai")
    end

    it "is nil when the provider a message names is not registered" do
      message = CrystalLLM::Message.new(role: :assistant, content: "ok", model: "claude-haiku-4-5", provider: "custom")

      message.model_info.should be_nil
    end

    it "keeps a model it is assigned" do
      model = priced_model
      message = CrystalLLM::Message.new(role: :assistant, content: "ok", model: "missing-model")

      message.model_info = model

      message.model_info.should be(model)
    end
  end

  describe "#to_h" do
    it "includes finish_reason when present" do
      message = CrystalLLM::Message.new(role: :assistant, content: "Hello", finish_reason: "length")

      message.finish_reason.should eq("length")
      message.to_h["finish_reason"].should eq(JSON::Any.new("length"))
    end

    it "includes cache_until_here when marked" do
      message = CrystalLLM::Message.new(role: :user, content: "Hello").cache_until_here

      message.to_h["cache_until_here"].should eq(JSON::Any.new(true))
    end

    it "rebuilds a message without content" do
      asked = CrystalLLM::Message.new(role: :user, content: nil, attachments: [IMAGE_PATH])
      thought = CrystalLLM::Message.new(role: :assistant, content: nil, thinking: "Considering",
        finish_reason: :max_tokens)

      asked, thought = {CrystalLLM::Message.new(asked.to_h), CrystalLLM::Message.new(thought.to_h)}

      {asked.content, thought.content}.should eq({nil, nil})
      asked.attachments.size.should eq(1)
      thought.finish_reason.should eq("max_tokens")
      thought.thinking.not_nil!.text.should eq("Considering")
    end

    it "holds only what the message has" do
      CrystalLLM::Message.new(role: :user, content: "Hello").to_h
        .should eq(json_hash(%({"role": "user", "content": "Hello"})))
      CrystalLLM::Message.new(role: :assistant, content: nil).to_h.should eq(json_hash(%({"role": "assistant"})))
    end

    it "merges the token counts in" do
      message = CrystalLLM::Message.new(role: :assistant, content: "Hi", input_tokens: 3, output_tokens: 4)

      message.to_h.should eq(json_hash(
        %({"role": "assistant", "content": "Hi", "input_tokens": 3, "output_tokens": 4})
      ))
    end
  end

  describe "#truncated?" do
    it "is true when a token limit stopped the response" do
      CrystalLLM::Message.new(role: :assistant, content: "Hi", finish_reason: :max_tokens).truncated?.should be_true
      CrystalLLM::Message.new(role: :assistant, content: "Hi", finish_reason: :stop).truncated?.should be_false
    end
  end

  describe "#model_id" do
    it "returns the same id as #model" do
      CrystalLLM::Message.new(role: :assistant, content: "Hi", model: "some-model").model_id.should eq("some-model")
      CrystalLLM::Message.new(role: :user, content: "Hi").model_id.should be_nil
    end
  end

  describe "finish reason predicates" do
    it "returns true on the normalized reasons" do
      CrystalLLM::Message.new(role: :assistant, content: "Hello", finish_reason: "stop").stopped?.should be_true
      CrystalLLM::Message.new(role: :assistant, content: "Hello", finish_reason: "max_tokens")
        .max_tokens?.should be_true
      CrystalLLM::Message.new(role: :assistant, content: "Hello", finish_reason: "tool_calls")
        .tool_call_stop?.should be_true
      CrystalLLM::Message.new(role: :assistant, content: "Hello", finish_reason: "content_filter")
        .content_filtered?.should be_true
    end

    it "leaves provider spellings to the protocols" do
      message = CrystalLLM::Message.new(role: :assistant, content: "Hello", finish_reason: "end_turn")

      message.stopped?.should be_false
      message.finish_reason.should eq("end_turn")
    end

    it "returns false when finish_reason is nil or unknown" do
      [nil, "weird_provider_value"].each do |finish_reason|
        message = CrystalLLM::Message.new(role: :assistant, content: "Hello", finish_reason: finish_reason)

        message.stopped?.should be_false
        message.max_tokens?.should be_false
        message.tool_call_stop?.should be_false
        message.content_filtered?.should be_false
        message.halted?.should be_false
        message.cancelled?.should be_false
      end
    end

    it "is inherited by streaming chunks" do
      CrystalLLM::Chunk.new(role: :assistant, content: nil, finish_reason: "max_tokens").max_tokens?.should be_true
    end

    it "reports a tool-call stop even when the provider says the turn completed" do
      message = CrystalLLM::Message.new(role: :assistant, content: nil, tool_calls: {"call_1" => tool_call},
        finish_reason: "stop")

      message.tool_call_stop?.should be_true
      message.stopped?.should be_false
    end

    it "reports a halted and a cancelled message" do
      CrystalLLM::Message.new(role: :tool, content: "Done", tool_call_id: "call_1", finish_reason: :halted)
        .halted?.should be_true
      message = CrystalLLM::Message.new(role: :assistant, content: "Par")

      message.mark_cancelled.should be(message)
      message.cancelled?.should be_true
      message.finish_reason.should eq("cancelled")
    end
  end

  describe "#tool_results" do
    it "returns the tool result messages answering the calls" do
      call = CrystalLLM::Message.new(role: :assistant, content: "",
        tool_calls: {"call_1" => tool_call, "call_2" => tool_call("call_2", "time")})
      weather_result = CrystalLLM::Message.new(role: :tool, content: "sunny", tool_call_id: "call_1")
      time_result = CrystalLLM::Message.new(role: :tool, content: "noon", tool_call_id: "call_2")
      SpecConversation.new([call, weather_result, time_result])

      call.tool_results.should eq([weather_result, time_result])
      weather_result.tool_results.should be_empty
      weather_result.tool_result?.should be_true
      call.tool_result?.should be_false
    end

    it "is empty outside a conversation" do
      call = CrystalLLM::Message.new(role: :assistant, content: "", tool_calls: {"call_1" => tool_call})

      call.tool_results.should be_empty
    end
  end

  describe "#provider_call_id" do
    it "is the provider's id of the call a tool result answers" do
      call = CrystalLLM::Message.new(role: :assistant, content: "",
        tool_calls: {"invocation_1" => CrystalLLM::ToolCall.new(id: "invocation_1", provider_call_id: "toolu_1",
          name: "weather")})
      result = CrystalLLM::Message.new(role: :tool, content: "sunny", tool_call_id: "invocation_1")
      stray = CrystalLLM::Message.new(role: :tool, content: "noon", tool_call_id: "invocation_2")

      result.provider_call_id.should eq("invocation_1")
      SpecConversation.new([call, result, stray])

      result.provider_call_id.should eq("toolu_1")
      stray.provider_call_id.should eq("invocation_2")
      call.provider_call_id.should be_nil
    end
  end

  describe "#inspect" do
    it "summarizes the message on one line" do
      message = CrystalLLM::Message.new(role: :assistant, content: "", tool_calls: {"call_1" => tool_call},
        model: "some-model", finish_reason: "tool_calls")

      message.inspect.should eq(
        %(#<CrystalLLM::Message role: "assistant", tool_calls: ["weather"], model: "some-model", ) +
        %(finish_reason: "tool_calls">)
      )
    end
  end

  it "travels in an instrumentation payload" do
    message = CrystalLLM::Message.new(role: :assistant, content: "Hi", tool_calls: {"call_1" => tool_call})
    seen = nil

    CrystalLLM.instrument("spec.crystal_llm", response: message, messages_after: [message],
      tool_call: message.tool_calls.first, tool_calls: message.tool_calls) do |event|
      seen = event["response"]?
    end

    seen.as(CrystalLLM::Message).should be(message)
  end
end
