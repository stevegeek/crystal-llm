# ported from spec/ruby_llm/chat_halt_spec.rb @ ruby_llm 2.3.0. Crystal runs
# tool calls on fibers only, so `concurrency: :threads` is
# `concurrency: :fibers`.

require "./spec_helper"
require "./support/chat_helpers"

module ChatHaltSpec
  class_getter ran = [] of String

  class Conclude < CrystalLLM::Tool
    def self.tool_name : String
      "conclude"
    end

    def execute
      halt "Filed as a bug"
    end
  end

  class ConcludeMidway < CrystalLLM::Tool
    def self.tool_name : String
      "conclude_midway"
    end

    def execute
      halt({status: "filed"})
      ChatHaltSpec.ran << "after_halt"
    end
  end

  class Lookup < CrystalLLM::Tool
    def self.tool_name : String
      "lookup"
    end

    def execute
      "found"
    end
  end

  def self.calls(*names : String) : CrystalLLM::Message
    tool_calls = names.to_a.map_with_index { |name, index| CrystalLLM::ToolCall.new(id: "call_#{index}", name: name) }
    CrystalLLM::Message.new(role: :assistant, content: "", tool_calls: tool_calls)
  end

  def self.answer(content : String = "done") : CrystalLLM::Message
    CrystalLLM::Message.new(role: :assistant, content: content, input_tokens: 1, output_tokens: 1)
  end
end

describe CrystalLLM::Chat do
  before_each { ChatHaltSpec.ran.clear }

  it "ends the turn after the round, without asking the model again" do
    calls = ChatSpec.script(ChatHaltSpec.calls("conclude"), ChatHaltSpec.answer)
    chat = ChatSpec.scripted_chat.with_tools(ChatHaltSpec::Conclude)

    response = chat.ask("Triage this")

    calls.size.should eq(1)
    response.tool_result?.should be_true
    response.halted?.should be_true
    response.content.should eq("Filed as a bug")
    chat.complete?.should be_true
    chat.waiting?.should be_false
  end

  it "stops the tool where it calls halt" do
    ChatSpec.script(ChatHaltSpec.calls("conclude_midway"), ChatHaltSpec.answer)
    chat = ChatSpec.scripted_chat.with_tools(ChatHaltSpec::ConcludeMidway)

    chat.ask("Triage this")

    ChatHaltSpec.ran.should be_empty
    chat.messages.last.content.should eq(%({"status":"filed"}))
    chat.complete?.should be_true
  end

  it "runs the rest of the round before ending the turn" do
    calls = ChatSpec.script(ChatHaltSpec.calls("conclude", "lookup"), ChatHaltSpec.answer)
    chat = ChatSpec.scripted_chat.with_tools(ChatHaltSpec::Conclude, ChatHaltSpec::Lookup)
      .with_tool_options(concurrency: :fibers)

    chat.ask("Triage this")

    chat.messages.select(&.tool_result?).map(&.content.to_s).sort.should eq(["Filed as a bug", "found"])
    calls.size.should eq(1)
    chat.complete?.should be_true
  end

  it "returns the halted result when another call of the round finishes after it" do
    ChatSpec.script(ChatHaltSpec.calls("conclude", "lookup"), ChatHaltSpec.answer)
    chat = ChatSpec.scripted_chat.with_tools(ChatHaltSpec::Conclude, ChatHaltSpec::Lookup)

    response = chat.ask("Triage this")

    chat.messages.last.content.should eq("found")
    response.halted?.should be_true
    response.content.should eq("Filed as a bug")
  end

  it "knows the turn ended when the transcript holds only the halted result" do
    ChatSpec.script
    chat = ChatSpec.scripted_chat
    chat.add_message(CrystalLLM::Message.new(role: :tool, content: "Filed", tool_call_id: "call_0",
      finish_reason: :halted))

    chat.complete?.should be_true
  end

  it "returns nil from step and leaves complete alone once halted" do
    calls = ChatSpec.script(ChatHaltSpec.calls("conclude"), ChatHaltSpec.answer)
    chat = ChatSpec.scripted_chat.with_tools(ChatHaltSpec::Conclude)
    chat.ask_later("Triage this")

    chat.step
    chat.step

    chat.step.should be_nil
    chat.complete.try(&.halted?).should be_true
    calls.size.should eq(1)
  end

  it "starts a new turn on the next ask, sending the halted result as usual" do
    calls = ChatSpec.script(ChatHaltSpec.calls("conclude"), ChatHaltSpec.answer("Anything else?"))
    chat = ChatSpec.scripted_chat.with_tools(ChatHaltSpec::Conclude)
    chat.ask("Triage this")

    chat.ask("Thanks").content.should eq("Anything else?")
    calls.last.messages.map(&.role).should eq(%w[user assistant tool user])
  end

  it "takes queued messages after the halted turn, as after an answer" do
    ChatSpec.script(ChatHaltSpec.calls("conclude"), ChatHaltSpec.answer("Next one"))
    chat = ChatSpec.scripted_chat.with_tools(ChatHaltSpec::Conclude)
    chat.ask("Triage this")
    chat.queue("And this one", steer: false)

    chat.complete.try(&.content).should eq("Next one")
  end

  it "leaves a halted chat out of batches, which take chats awaiting the model" do
    ChatSpec.script(ChatHaltSpec.calls("conclude"), ChatHaltSpec.answer)
    chat = ChatSpec.scripted_chat.with_tools(ChatHaltSpec::Conclude)
    chat.ask_later("Triage this")
    chat.step
    chat.run_tools

    expect_raises(ArgumentError, /awaiting the model/) { CrystalLLM.batch([chat]) }
  end

  it "keeps halting across a reload of the transcript" do
    ChatSpec.script(ChatHaltSpec.calls("conclude"), ChatHaltSpec.answer)
    chat = ChatSpec.scripted_chat.with_tools(ChatHaltSpec::Conclude)
    chat.ask("Triage this")

    copy = ChatSpec.scripted_chat
    chat.messages.each { |message| copy.add_message(CrystalLLM::Message.new(message.to_h)) }

    copy.complete?.should be_true
  end
end
