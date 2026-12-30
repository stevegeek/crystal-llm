# ported from spec/ruby_llm/chat_tool_workers_spec.rb @ ruby_llm 2.3.0. Crystal
# runs tool calls on fibers only, so `concurrency: :threads` is
# `concurrency: :fibers`.
# Not ported: "refuses 1.5", "refuses \"4\"", "refuses :many" and "refuses true"
# (`workers:` takes an Int, so these are compile errors in Crystal). The agent
# declares "scripted-1" where ruby_llm's runs on the default model.

require "./spec_helper"
require "./support/chat_helpers"

module ChatToolWorkersSpec
  class_property now = 0
  class_property peak = 0
  class_property together = 2

  class Lookup < CrystalLLM::Tool
    def self.tool_name : String
      "lookup"
    end

    def execute
      ChatToolWorkersSpec.now += 1
      ChatToolWorkersSpec.peak = {ChatToolWorkersSpec.peak, ChatToolWorkersSpec.now}.max
      deadline = Time.instant + 5.seconds
      until ChatToolWorkersSpec.peak >= ChatToolWorkersSpec.together || Time.instant > deadline
        sleep 1.millisecond
      end
      sleep 20.milliseconds
      ChatToolWorkersSpec.now -= 1
      "found"
    end
  end

  def self.chat : CrystalLLM::Chat
    ChatSpec.scripted_chat.with_tools(Lookup)
  end

  def self.calls(count : Int32) : CrystalLLM::Message
    tool_calls = Array.new(count) { |index| CrystalLLM::ToolCall.new(id: "call_#{index}", name: "lookup") }
    CrystalLLM::Message.new(role: :assistant, content: "", tool_calls: tool_calls)
  end

  def self.answer : CrystalLLM::Message
    CrystalLLM::Message.new(role: :assistant, content: "done", input_tokens: 1, output_tokens: 1)
  end

  class WorkersAgent < CrystalLLM::Agent
    model "scripted-1"
    tool_options concurrency: :fibers, workers: 3
  end
end

describe CrystalLLM::Chat do
  before_each do
    ChatToolWorkersSpec.now = 0
    ChatToolWorkersSpec.peak = 0
    ChatToolWorkersSpec.together = 2
  end

  describe "with_tool_options(workers:)" do
    it "is off by default" do
      ChatSpec.script
      ChatToolWorkersSpec.chat.tool_options[:workers].should be_nil
    end

    it "keeps the limit beside the other options and returns the chat" do
      ChatSpec.script
      chat = ChatToolWorkersSpec.chat

      chat.with_tool_options(concurrency: :fibers, workers: 4).should be(chat)
      chat.tool_options[:concurrency].should eq("fibers")
      chat.tool_options[:workers].should eq(4)
    end

    it "carries over to a copy of the chat" do
      ChatSpec.script
      ChatToolWorkersSpec.chat.with_tool_options(workers: 4).dup.tool_options[:workers].should eq(4)
    end

    it "runs every call of a response, no more than the workers at once" do
      ChatSpec.script(ChatToolWorkersSpec.calls(6), ChatToolWorkersSpec.answer)
      chat = ChatToolWorkersSpec.chat.with_tool_options(concurrency: :fibers, workers: 2)

      chat.ask("Go").content.should eq("done")
      ChatToolWorkersSpec.peak.should eq(2)
      chat.messages.count { |message| message.role == "tool" && message.content == "found" }.should eq(6)
    end

    it "resets with nil" do
      ChatToolWorkersSpec.together = 3
      ChatSpec.script(ChatToolWorkersSpec.calls(6), ChatToolWorkersSpec.answer)
      chat = ChatToolWorkersSpec.chat
      chat.with_tool_options(concurrency: :fibers, workers: 2).with_tool_options(workers: nil)
      chat.ask("Go")

      chat.tool_options[:workers].should be_nil
      ChatToolWorkersSpec.peak.should be >= 3
    end

    [0, -1].each do |value|
      it "refuses #{value.inspect}" do
        ChatSpec.script
        expect_raises(ArgumentError, "Invalid workers value: #{value.inspect}. Valid values are positive integers") do
          ChatToolWorkersSpec.chat.with_tool_options(workers: value)
        end
      end
    end

    it "sets the limit from an agent" do
      ChatSpec.script
      options = ChatToolWorkersSpec::WorkersAgent.new.chat.tool_options

      options[:concurrency].should eq("fibers")
      options[:workers].should eq(3)
    end
  end
end
