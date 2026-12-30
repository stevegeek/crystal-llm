# ported from spec/ruby_llm/protocol/native_content_spec.rb @ ruby_llm 2.3.0.

require "../spec_helper"
require "../support/fake_provider"

private class ProtocolSpecNativeStore < CrystalLLM::Models::Registry::Store
  def read : Array(CrystalLLM::Model)
    [FakeLLM.model("fake-1"), FakeLLM.model("fake-2")]
  end
end

# Keeps the raw content every model of the provider reads, and verifies
# thinking signatures.
private class ProtocolSpecPortableContent < FakeLLM::Chat
  def signature_for(message : CrystalLLM::Message) : String?
    own_signature(message)
  end

  private def portable_raw_content(message : CrystalLLM::Message) : JSON::Any?
    message.raw_content.try(&.["portable"]?)
  end
end

private def provider : FakeLLM::Provider
  FakeLLM::Provider.new(FakeLLM.config)
end

private def protocol : FakeLLM::Chat
  FakeLLM::Chat.new(provider, FakeLLM.model("fake-1"))
end

private def answer(provider : String?, model_id : String?, **native) : CrystalLLM::Message
  entries = [] of CrystalLLM::Accounting::Usage::Entry
  if provider
    entries << CrystalLLM::Accounting::Usage::Entry.new(operation: "chat", provider: provider, model: model_id,
      status: "succeeded")
  end
  CrystalLLM::Message.new(**native, role: "assistant", content: "Done.", usage_entries: entries)
end

describe CrystalLLM::Protocol::NativeContent do
  before_each do
    FakeLLM.register
    CrystalLLM.config.model_registry_store = ProtocolSpecNativeStore.new
    CrystalLLM::Models.reset!
  end

  it "leaves an answer without native content as it is" do
    message = answer("other", "other-1")

    protocol.preprocess_message(message).should be(message)
  end

  it "drops the raw content another model of the provider produced" do
    message = answer("fake", "fake-2", raw_content: JSON.parse(%([{"text": "Done."}])))

    protocol.preprocess_message(message).raw_content.should be_nil
  end

  it "treats a model the provider does not list as another model" do
    message = answer("fake", "unlisted-9", continuation: JSON::Any.new("next"))

    protocol.preprocess_message(message).continuation.should be_nil
  end

  it "keeps native content for the model that produced it" do
    message = answer("fake", "fake-1", continuation: JSON::Any.new("next"))

    protocol.preprocess_message(message).should be(message)
    protocol.preprocess_message(message).continuation.should eq(JSON::Any.new("next"))
  end

  it "drops everything native to another provider's model, and keeps the answer" do
    call = CrystalLLM::ToolCall.new(id: "call_1", name: "lookup", thought_signature: "sig")
    message = answer("other", "fake-1", thinking: CrystalLLM::Thinking.build(text: "hm", signature: "sig"),
      raw_content: JSON.parse(%({"blocks": []})), raw_reasoning: JSON.parse(%([{"id": "rs_1"}])),
      phase: "final_answer", continuation: JSON::Any.new("next"), tool_calls: [call])

    processed = protocol.preprocess_message(message)

    processed.should_not be(message)
    processed.content.should eq("Done.")
    processed.thinking.should be_nil
    processed.raw_content.should be_nil
    processed.raw_reasoning.should be_nil
    processed.phase.should be_nil
    processed.continuation.should be_nil
    processed.tool_calls.values.map(&.thought_signature).should eq([nil])
    processed.tool_calls.values.map(&.id).should eq(["call_1"])
    message.thinking.should_not be_nil
    message.tool_calls.values.map(&.thought_signature).should eq(["sig"])
  end

  it "treats a thought signature on a tool call as native content" do
    call = CrystalLLM::ToolCall.new(id: "call_1", name: "lookup", thought_signature: "sig")
    plain = CrystalLLM::ToolCall.new(id: "call_1", name: "lookup")

    protocol.preprocess_message(answer("fake", "fake-2", tool_calls: [call]))
      .tool_calls.values.map(&.thought_signature).should eq([nil])
    unsigned = answer("fake", "fake-2", tool_calls: [plain])
    protocol.preprocess_message(unsigned).should be(unsigned)
  end

  it "replays a message with no known producer as it is" do
    message = answer(nil, nil, continuation: JSON::Any.new("next"))

    protocol.preprocess_message(message).should be(message)
  end

  it "looks at the last attempt that succeeded" do
    failed = CrystalLLM::Accounting::Usage::Entry.new(operation: "chat", provider: "other", model: "other-1",
      status: "failed")
    succeeded = CrystalLLM::Accounting::Usage::Entry.new(operation: "chat", provider: "fake", model: "fake-1",
      status: "succeeded")
    message = CrystalLLM::Message.new(role: "assistant", content: "Done.", phase: "commentary",
      usage_entries: [succeeded, failed])

    protocol.preprocess_message(message).should be(message)
  end

  it "never touches a message that is not the assistant's" do
    entry = CrystalLLM::Accounting::Usage::Entry.new(operation: "chat", provider: "other", model: "other-1",
      status: "succeeded")
    message = CrystalLLM::Message.new(role: "user", content: "Hi", raw_content: JSON.parse(%({"a": 1})),
      usage_entries: [entry])

    protocol.preprocess_message(message).should be(message)
  end

  it "keeps native content of the provider's own models when the protocol has no model" do
    message = answer("fake", "fake-2", continuation: JSON::Any.new("next"))

    FakeLLM::Chat.new(provider).preprocess_message(message).should be(message)
  end

  it "treats an attempt that names no model as another model" do
    message = answer("fake", nil, continuation: JSON::Any.new("next"))

    protocol.preprocess_message(message).continuation.should be_nil
  end

  describe "#portable_raw_content" do
    it "keeps what every model of the provider reads for another model of the provider" do
      portable = ProtocolSpecPortableContent.new(provider, FakeLLM.model("fake-1"))
      raw = JSON.parse(%({"portable": {"search": "kept"}, "signature": "dropped"}))

      portable.preprocess_message(answer("fake", "fake-2", raw_content: raw)).raw_content
        .should eq(JSON.parse(%({"search": "kept"})))
      portable.preprocess_message(answer("other", "fake-2", raw_content: raw)).raw_content.should be_nil
    end
  end

  describe "#own_signature" do
    it "gives back only a signature this provider issued" do
      portable = ProtocolSpecPortableContent.new(provider, FakeLLM.model("fake-1"))
      thinking = CrystalLLM::Thinking.build(text: "hm", signature: "sig")

      portable.signature_for(answer("fake", "fake-2", thinking: thinking)).should eq("sig")
      portable.signature_for(answer("other", "other-1", thinking: thinking)).should be_nil
      portable.signature_for(answer(nil, nil, thinking: thinking)).should be_nil
      portable.signature_for(answer("fake", "fake-1")).should be_nil
    end
  end
end
