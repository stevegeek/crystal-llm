# ported from spec/ruby_llm/evaluation/evidence_spec.rb @ ruby_llm 2.3.0
#
# Not ported:
# - The half of "snapshots text and evidence before the returned chat
#   changes" that rewrites a message's content in place: Crystal Strings
#   are immutable. The half that adds a message later is ported.
require "../spec_helper"
require "../support/chat_helpers"
require "big"

private def refund_call : CrystalLLM::ToolCall
  CrystalLLM::ToolCall.new(id: "call-1", name: "lookup_order", arguments: {"order_id" => JSON::Any.new(42_i64)})
end

private def refund_chat(call : CrystalLLM::ToolCall = refund_call) : CrystalLLM::Chat
  chat = ChatSpec.chat
  chat.with_instructions("Verify before refunding.")
  chat.add_message(role: :user, content: "Refund order 42")
  chat.add_message(role: :assistant, content: "", tool_calls: [call])
  chat.add_message(role: :tool, content: "Order verified", tool_call_id: call.id)
  chat.add_message(role: :assistant, content: "Your refund is approved.", finish_reason: "stop")
  chat
end

private def halted_chat : CrystalLLM::Chat
  chat = refund_chat
  chat.messages.pop(2)
  chat.add_message(role: :tool, content: "Refund queued", tool_call_id: "call-1", finish_reason: "halted")
  chat
end

private def outputs(value) : Array(String?)
  result = evidence(value)
  [result.output.value(String?), result.data["output"].as_s?]
end

private def compaction(content : String, marker, extra = {} of String => String) : CrystalLLM::Message
  raw = JSON.parse(extra.to_json).as_h
  raw[CrystalLLM::Message::COMPACTION] = JSON.parse(marker.to_json)
  CrystalLLM::Message.new(role: :assistant, content: content, raw_content: JSON::Any.new(raw))
end

private def summary : CrystalLLM::Message
  compaction("The summary.", {kept: 1, left_out: 0})
end

private def with_summarized_chat(&) : Nil
  replies = [FakeLLM.message("Answer 6", input: 1_200, output: 5),
             FakeLLM.chunks("The summary.", input: 300, output: 40)]
  ChatSpec.with_server(replies) do
    chat = ChatSpec.chat.with_compaction(at: 1_000)
    6.times do |turn|
      chat.add_message(role: :user, content: "Question #{turn}")
      chat.add_message(role: :assistant, content: "Answer #{turn} #{"detail " * 20}", input_tokens: 100)
    end
    chat.ask("Question 6")
    yield chat
  end
end

private def evidence(value, **options)
  CrystalLLM::Evaluation::Evidence.new(value, **options)
end

private def adapter(type : T.class, &block : T -> U) forall T, U
  [CrystalLLM::Evaluation::Evidence::Adapter::Of(T, U).new(&block)] of CrystalLLM::Evaluation::Evidence::Adapter
end

class EvidenceSpecLookup < CrystalLLM::Tool
  requires_approval

  def self.tool_name : String
    "lookup_order"
  end

  def execute
    raise "This tool must not run while collecting evidence"
  end
end

class EvidenceSpecAsking < CrystalLLM::Tool
  def self.tool_name : String
    "find_order"
  end

  def execute
    ask("Which order?")
  end
end

class EvidenceSpecOpaque
end

alias EvidenceSpecCycle = Array(EvidenceSpecCycle)

describe CrystalLLM::Evaluation::Evidence do
  it "keeps a BigDecimal or BigRational output as a number" do
    evidence(BigDecimal.new("12.5")).data.should eq(12.5)
    evidence(BigRational.new(1, 2)).data.should eq(0.5)
  end

  it "lets an adapter decide how a BigDecimal is sent" do
    adapted = evidence(BigDecimal.new("12.5"), adapters: adapter(BigDecimal, &.to_s))

    adapted.data.should eq("12.5")
  end

  it "preserves the conversation and tool results without raw provider payloads" do
    call = refund_call
    result = evidence(refund_chat(call))

    result.output.should eq("Your refund is approved.")
    result.messages.map(&.role).should eq(%w[system user assistant tool assistant])
    result.tool_calls.should eq([call])
    result.data["messages"][3]["content"].should eq("Order verified")
    result.data["messages"][3]["tool_call_id"].should eq("call-1")
    result.data["complete"].should eq(true)
    result.data["messages"].as_a.last.as_h.has_key?("raw_reasoning").should be_false
  end

  it "normalizes an Agent through its existing chat" do
    chat = refund_chat
    evidence(CrystalLLM::Agent.new(chat: chat)).data.should eq(evidence(chat).data)
  end

  it "includes only supplied evidence for a standalone Message" do
    result = evidence(refund_chat.messages.last)

    result.messages.size.should eq(1)
    result.data["content"].should eq("Your refund is approved.")
  end

  it "exposes earlier tool calls for a returned Agent but not for its final Message" do
    call = refund_call
    chat = refund_chat(call)
    evidence(CrystalLLM::Agent.new(chat: chat)).tool_calls.should eq([call])
    evidence(chat.messages.last).tool_calls.should be_empty
  end

  it "evaluates requested tool calls without executing them" do
    call = refund_call
    result = evidence(call)

    result.tool_calls.should eq([call])
    result.data["name"].should eq("lookup_order")
    result.data["arguments"].should eq(JSON.parse(%({"order_id": 42})))
    result.data.as_h.has_key?("thought_signature").should be_false
  end

  it "recursively handles structured values and typed results" do
    values = [false, 0, nil, {"call" => refund_call, "verdict" => CrystalLLM::Probability.new(probability: 0.8)}]
    result = evidence(values)

    result.data.as_a.last["verdict"].should eq(JSON.parse(%({"type": "probability", "probability": 0.8})))
    result.data.as_a.first(3).should eq([false, 0, nil])
  end

  it "does not reinterpret an ordinary string as a file or URL" do
    result = evidence("https://example.com/private")

    result.data.should eq("https://example.com/private")
    result.attachments.should be_empty
  end

  it "preserves attachments separately from textual evidence" do
    attachment = CrystalLLM::Attachment.new("https://example.com/receipt.png")
    message = CrystalLLM::Message.new(role: :assistant, content: "Receipt", attachments: [attachment])
    result = evidence(message)

    result.attachments.should eq([attachment])
    result.data["attachments"].should eq(JSON.parse(%([{"attachment": 1, "filename": "receipt.png", "content_type": "image/png"}])))
  end

  it "requires explicit conversion for unsupported objects and detects cycles" do
    expect_raises(ArgumentError, /adapt/) { evidence(EvidenceSpecOpaque.new) }
    converted = evidence(EvidenceSpecOpaque.new, adapters: adapter(EvidenceSpecOpaque) { |_value| "Converted" })
    converted.data.should eq("Converted")
    cycle = [] of EvidenceSpecCycle
    cycle << cycle
    expect_raises(ArgumentError, /cycle/) { evidence(cycle) }
  end

  it "snapshots evidence before the returned chat changes" do
    chat = refund_chat
    result = evidence(chat)
    chat.add_message(role: :user, content: "Another question")

    result.data["messages"].as_a.last["content"].should eq("Your refund is approved.")
    result.messages.size.should eq(5)
  end

  it "preserves incomplete conversation state instead of inventing a final answer" do
    chat = refund_chat
    chat.messages.pop
    result = evidence(chat)

    result.data["complete"].should eq(false)
    result.data["messages"].as_a.last["role"].should eq("tool")
  end

  it "takes the result a tool halted the last turn with as the output" do
    chat = halted_chat
    outputs(chat).should eq(["Refund queued", "Refund queued"])
    chat.add_message(role: :user, content: "Is it done?")
    chat.add_message(role: :assistant, content: "It is.")

    outputs(chat).should eq(["It is.", "It is."])
  end

  it "waits for every result of a round before taking a halted one as the output" do
    round = %w[call-2 call-3].map do |id|
      CrystalLLM::ToolCall.new(id: id, name: "issue_refund", arguments: {} of String => JSON::Any)
    end
    chat = refund_chat
    chat.messages.pop(2)
    chat.add_message(role: :assistant, content: "Working on it", tool_calls: round)
    chat.add_message(role: :tool, content: "Refund queued", tool_call_id: "call-2", finish_reason: "halted")
    outputs(chat).should eq(["Working on it", "Working on it"])
    chat.add_message(role: :tool, content: "Refunded", tool_call_id: "call-3")

    outputs(chat).should eq(["Refund queued", "Refund queued"])
  end

  describe "after compaction" do
    it "takes the answer instead of the summary written after it" do
      with_summarized_chat do |chat|
        result = evidence(chat)

        chat.messages.last.content.should eq("The summary.")
        chat.messages.last.role.should eq("assistant")
        outputs(chat).should eq(["Answer 6", "Answer 6"])
        evidence(CrystalLLM::Agent.new(chat: chat)).output.should eq("Answer 6")
        result.messages.last.content.should eq("The summary.")
      end
    end

    it "takes a halted result before a summary as the output" do
      chat = halted_chat
      chat.add_message(summary)

      outputs(chat).should eq(["Refund queued", "Refund queued"])
    end

    it "takes an answer given after the summary" do
      chat = refund_chat
      chat.add_message(summary)
      chat.add_message(role: :user, content: "And now?")
      chat.add_message(role: :assistant, content: "Still approved.")

      evidence(chat).output.should eq("Still approved.")
    end

    it "takes the answer instead of the provider's compacted context or a summary that never arrived" do
      empty = {} of String => String
      chat = refund_chat
      chat.add_message(compaction("", empty, {object: "response.compaction", output: [] of String}))
      chat.add_message(compaction("", empty))

      outputs(chat).should eq(["Your refund is approved.", "Your refund is approved."])
    end

    it "keeps a summary evaluated on its own as the output" do
      evidence(summary).output.should eq("The summary.")
    end
  end

  it "has no output for a chat without an assistant message" do
    outputs(ChatSpec.chat).should eq([nil, nil])
  end

  it "distinguishes a change waiting for approval from an executed tool" do
    chat = refund_chat
    chat.with_tools(EvidenceSpecLookup.new)
    chat.messages.pop(2)
    result = evidence(chat)

    result.data["complete"].should eq(false)
    result.data["waiting"].should eq(true)
    result.data["pending_questions"].should eq(JSON.parse(%(["call-1"])))
    result.data["messages"].as_a.last["role"].should eq("assistant")
    result.data["messages"].as_a.none? { |message| message["role"] == "tool" }.should be_true
  end

  it "lists every question the chat waits on, not only approvals" do
    call = CrystalLLM::ToolCall.new(id: "call-1", name: "find_order")
    ChatSpec.script(CrystalLLM::Message.new(role: :assistant, content: "", tool_calls: [call]))
    chat = ChatSpec.scripted_chat.with_tools(EvidenceSpecAsking)
    chat.ask("Refund my order")
    asked = chat.pending_questions
    asked.map(&.approval?).should eq([false])

    evidence(chat).data["pending_questions"].should eq(JSON.parse(asked.map(&.id).to_json))
  end

  it "keeps transcripts of nested agents distinct" do
    chat = refund_chat
    result = evidence([CrystalLLM::Agent.new(chat: chat), {"second" => chat}])

    result.data[0]["output"].should eq("Your refund is approved.")
    result.data[1]["second"]["output"].should eq("Your refund is approved.")
  end

  it "adapts public operation results without provider payloads" do
    transcription = CrystalLLM::Transcription.new(text: "Good morning", model: "whisper-1")
    embedding = CrystalLLM::Embedding.new(vectors: [0.25, -0.5], model: "embed-1")
    moderation = CrystalLLM::Moderation::Result.new(flagged: false, categories: [] of String,
      category_scores: {} of String => Float64)

    evidence(transcription).data["text"].should eq("Good morning")
    evidence(embedding).data["vectors"].should eq(JSON.parse("[0.25, -0.5]"))
    evidence(moderation).data["flagged"].should eq(false)
  end

  it "carries media bytes as attachments instead of putting binary data in the prompt" do
    image = CrystalLLM::Image.new(data: "aGVsbG8=", mime_type: "image/png")
    speech = CrystalLLM::Speech.new(data: "hello", model: "tts-1", mime_type: "audio/mpeg")

    evidence(image).attachments.should eq(["data:image/png;base64,aGVsbG8="])
    evidence(speech).attachments.should eq(["data:audio/mpeg;base64,aGVsbG8="])
    evidence(speech).data.as_h.has_key?("data").should be_false
  end

  it "rejects non-finite numbers and conflicting JSON keys" do
    expect_raises(ArgumentError, /finite/) { evidence(Float64::NAN) }
    expect_raises(ArgumentError, /Duplicate/) { evidence({:value => 1, "value" => 2}) }
  end

  it "preserves native score distributions with integer level indexes" do
    score = CrystalLLM::Score.new(score: 0.8, levels: %w[Bad Good], probabilities: {0 => 0.2, 1 => 0.8}, confidence: 0.6)
    result = evidence(score)

    result.data["probabilities"].should eq(JSON.parse(%({"0": 0.2, "1": 0.8})))
    expect_raises(ArgumentError, /Duplicate/) { evidence({0 => "First", "0" => "Second"}) }
  end
end
