# ported from spec/ruby_llm/chat_tool_rounds_spec.rb @ ruby_llm 2.3.0
# Not ported: "refuses 1.5", "refuses \"25\"", "refuses :many", "refuses true"
# and "names rounds among the valid options" (`rounds:` takes an Int and the
# options are keyword arguments, so these are compile errors in Crystal).
# The agent runs on "scripted-1" where ruby_llm's runs on an Anthropic model.

require "./spec_helper"
require "./support/chat_helpers"

module ChatToolRoundsSpec
  class_property counter = 0

  class Lookup < CrystalLLM::Tool
    def self.tool_name : String
      "lookup"
    end

    def execute
      "found"
    end
  end

  class Charge < CrystalLLM::Tool
    requires_approval

    def self.tool_name : String
      "charge"
    end

    def execute
      "charged"
    end
  end

  class Conclude < CrystalLLM::Tool
    def self.tool_name : String
      "conclude"
    end

    def execute
      halt "Filed"
    end
  end

  def self.chat : CrystalLLM::Chat
    ChatSpec.scripted_chat.with_tools(Lookup)
  end

  def self.calls(*names : String) : CrystalLLM::Message
    tool_calls = names.map do |name|
      @@counter += 1
      CrystalLLM::ToolCall.new(id: "call_#{@@counter}", name: name)
    end
    CrystalLLM::Message.new(role: :assistant, content: "", tool_calls: tool_calls.to_a)
  end

  def self.answer : CrystalLLM::Message
    CrystalLLM::Message.new(role: :assistant, content: "done", input_tokens: 1, output_tokens: 1)
  end

  class RoundsAgent < CrystalLLM::Agent
    model "scripted-1"
    tools Lookup
    tool_options rounds: 2
  end

  # Scripts twelve rounds of lookups: the loop must stop before it runs out.
  def self.looping : Array(ChatSpec::Call)
    ChatSpec.script(Array.new(12) { calls("lookup").as(ChatSpec::Reply) })
  end
end

describe CrystalLLM::Chat do
  describe "with_tool_options(rounds:)" do
    it "is off by default" do
      ChatSpec.script
      ChatSpec.scripted_chat.tool_options[:rounds].should be_nil
    end

    it "keeps the limit beside the other options and returns the chat" do
      ChatSpec.script
      chat = ChatToolRoundsSpec.chat

      chat.with_tool_options(rounds: 25, calls: :one).should be(chat)
      chat.tool_options[:rounds].should eq(25)
      chat.tool_options[:calls].should eq("one")
    end

    it "carries over to a copy of the chat" do
      ChatSpec.script
      ChatToolRoundsSpec.chat.with_tool_options(rounds: 25).dup.tool_options[:rounds].should eq(25)
    end

    it "leaves the limit alone when another option changes" do
      ChatSpec.script
      chat = ChatToolRoundsSpec.chat
      chat.with_tool_options(rounds: 25).with_tool_options(calls: :one)

      chat.tool_options[:rounds].should eq(25)
    end

    it "resets with nil" do
      ChatSpec.script(ChatToolRoundsSpec.calls("lookup"), ChatToolRoundsSpec.calls("lookup"), ChatToolRoundsSpec.answer)
      chat = ChatToolRoundsSpec.chat
      chat.with_tool_options(rounds: 1).with_tool_options(rounds: nil)

      chat.ask("Go").content.should eq("done")
      chat.tool_options[:rounds].should be_nil
    end

    [0, -1].each do |value|
      it "refuses #{value.inspect}" do
        ChatSpec.script
        expect_raises(ArgumentError, "Invalid rounds value: #{value.inspect}. Valid values are positive integers") do
          ChatToolRoundsSpec.chat.with_tool_options(rounds: value)
        end
      end
    end

    it "stays out of what the provider receives" do
      calls = ChatSpec.script(ChatToolRoundsSpec.answer)

      ChatToolRoundsSpec.chat.with_tool_options(rounds: 2).ask("Go")

      calls.first.tool_prefs.should eq({"choice" => JSON::Any.new(nil), "calls" => JSON::Any.new(nil)})
    end
  end

  describe "the limit" do
    it "lets the loop run past 25 rounds without one" do
      replies = Array.new(40) { ChatToolRoundsSpec.calls("lookup").as(ChatSpec::Reply) }
      replies << ChatToolRoundsSpec.answer
      calls = ChatSpec.script(replies)

      ChatToolRoundsSpec.chat.ask("Go").content.should eq("done")
      calls.size.should eq(41)
    end

    it "stops after the last round and before the next model call" do
      calls = ChatToolRoundsSpec.looping
      chat = ChatToolRoundsSpec.chat.with_tool_options(rounds: 3)

      expect_raises(CrystalLLM::ToolRoundLimitError) { chat.ask("Go") }
      calls.size.should eq(3)
    end

    it "says the limit and how to continue" do
      ChatToolRoundsSpec.looping
      chat = ChatToolRoundsSpec.chat.with_tool_options(rounds: 3)

      error = expect_raises(CrystalLLM::ToolRoundLimitError) { chat.ask("Go") }
      error.message.should eq(
        "Reached the tool round limit (3). Every tool call has its result, so call complete to continue, " \
        "or raise the limit with with_tool_options(rounds:).")
    end

    it "is not a failed provider request" do
      {{ CrystalLLM::ToolRoundLimitError.superclass.stringify }}.should eq("Exception")
    end

    it "leaves no tool call unanswered" do
      ChatToolRoundsSpec.looping
      chat = ChatToolRoundsSpec.chat.with_tool_options(rounds: 2)

      expect_raises(CrystalLLM::ToolRoundLimitError) { chat.ask("Go") }

      chat.messages.map(&.role).should eq(%w[user assistant tool assistant tool])
      chat.waiting?.should be_false
      chat.complete?.should be_false
    end

    it "counts a response with several calls as one round" do
      calls = ChatSpec.script(ChatToolRoundsSpec.calls("lookup", "lookup", "lookup"),
        ChatToolRoundsSpec.calls("lookup"), ChatToolRoundsSpec.answer)
      chat = ChatToolRoundsSpec.chat.with_tool_options(rounds: 2)

      expect_raises(CrystalLLM::ToolRoundLimitError) { chat.ask("Go") }
      calls.size.should eq(2)
      chat.messages.count(&.tool_result?).should eq(4)
    end

    it "lets the model answer within the limit" do
      ChatSpec.script(ChatToolRoundsSpec.calls("lookup"), ChatToolRoundsSpec.answer)

      ChatToolRoundsSpec.chat.with_tool_options(rounds: 2).ask("Go").content.should eq("done")
    end

    it "does not count a reply without tool calls" do
      ChatSpec.script(ChatToolRoundsSpec.answer, ChatToolRoundsSpec.answer)
      chat = ChatToolRoundsSpec.chat.with_tool_options(rounds: 1)

      chat.ask("First")

      chat.ask("Second").content.should eq("done")
    end

    it "does not count a reply without tool calls when a queued message goes on with the turn" do
      holder = [] of CrystalLLM::Chat
      first = Proc(ChatSpec::Call, CrystalLLM::Message).new do |_call|
        holder.first.queue("Use the EU file")
        ChatToolRoundsSpec.answer
      end
      calls = ChatSpec.script(first, ChatToolRoundsSpec.answer)
      chat = ChatToolRoundsSpec.chat.with_tool_options(rounds: 1)
      holder << chat

      chat.ask("Go").content.should eq("done")
      calls.size.should eq(2)
    end

    it "ends the turn when a tool halts on the last round" do
      ChatSpec.script(ChatToolRoundsSpec.calls("conclude"))
      chat = ChatToolRoundsSpec.chat.with_tools(ChatToolRoundsSpec::Conclude).with_tool_options(rounds: 1)

      chat.ask("Go").content.should eq("Filed")
    end

    it "keeps a queued message for the next complete" do
      ChatToolRoundsSpec.looping
      chat = ChatToolRoundsSpec.chat.with_tool_options(rounds: 1)
      chat.after_tool_result { chat.queue("Use the EU file") if chat.queued_messages.empty? }

      expect_raises(CrystalLLM::ToolRoundLimitError) { chat.ask("Go") }
      chat.queued_messages.map(&.content).should eq(["Use the EU file"])
    end
  end

  describe "counting" do
    it "starts again on each complete" do
      calls = ChatToolRoundsSpec.looping
      chat = ChatToolRoundsSpec.chat.with_tool_options(rounds: 2)
      expect_raises(CrystalLLM::ToolRoundLimitError) { chat.ask("Go") }

      expect_raises(CrystalLLM::ToolRoundLimitError) { chat.complete }
      calls.size.should eq(4)
    end

    it "lets complete keep going to the answer" do
      ChatSpec.script(ChatToolRoundsSpec.calls("lookup"), ChatToolRoundsSpec.answer)
      chat = ChatToolRoundsSpec.chat.with_tool_options(rounds: 1)
      expect_raises(CrystalLLM::ToolRoundLimitError) { chat.ask("Go") }

      chat.complete.try(&.content).should eq("done")
    end

    it "starts again after a pause for a person, and the answered round does not count" do
      calls = ChatSpec.script(ChatToolRoundsSpec.calls("lookup"), ChatToolRoundsSpec.calls("charge"),
        ChatToolRoundsSpec.calls("lookup"), ChatToolRoundsSpec.calls("lookup"), ChatToolRoundsSpec.answer)
      chat = ChatToolRoundsSpec.chat.with_tools(ChatToolRoundsSpec::Charge).with_tool_options(rounds: 2)

      chat.ask("Go")
      chat.waiting?.should be_true
      questions = chat.pending_questions
      questions.size.should eq(1)
      questions.first.approve

      expect_raises(CrystalLLM::ToolRoundLimitError) { chat.complete }
      calls.size.should eq(4)
    end

    it "does not limit a loop driven with step" do
      ChatToolRoundsSpec.looping
      chat = ChatToolRoundsSpec.chat.with_tool_options(rounds: 1)
      chat.ask_later("Go")

      6.times { chat.step }

      chat.messages.count(&.tool_result?).should eq(3)
    end
  end

  describe "what complete returns" do
    it "is the system message of a chat with nothing else" do
      ChatSpec.script
      chat = ChatToolRoundsSpec.chat
      chat.with_instructions("Be terse")

      chat.complete.try(&.role).should eq("system")
    end

    it "is the last message outside the instructions added after the reply" do
      ChatSpec.script(ChatToolRoundsSpec.answer)
      chat = ChatToolRoundsSpec.chat
      chat.ask("Go")
      chat.with_instructions("Be terse", append: true)

      chat.complete.try(&.role).should eq("assistant")
    end
  end

  describe "on an agent" do
    it "takes rounds through the macro" do
      ChatToolRoundsSpec.looping
      agent = ChatToolRoundsSpec::RoundsAgent.new
      agent.tool_options[:rounds].should eq(2)

      expect_raises(CrystalLLM::ToolRoundLimitError) { agent.ask("Go") }
    end
  end
end
