# ported from spec/ruby_llm/chat_exclusive_tools_spec.rb @ ruby_llm 2.3.0.
# Crystal runs tool calls on fibers only, so the examples run once, with
# `concurrency: :fibers`, where ruby_llm runs them with threads and with
# fibers. The tool that pauses on a task reads whether it finished from a
# class property.

require "./spec_helper"
require "./support/chat_helpers"

module ChatExclusiveToolsSpec
  class_getter log = [] of {String, String}
  class_property? finished = false

  macro logged_tool(class_name, name, alone = false, approval = false)
    class {{ class_name.id }} < CrystalLLM::Tool
      {% if alone %}exclusive{% end %}
      {% if approval %}requires_approval{% end %}

      def self.tool_name : String
        {{ name }}
      end

      def execute
        ChatExclusiveToolsSpec.log << {"start", {{ name }}}
        sleep 20.milliseconds
        ChatExclusiveToolsSpec.log << {"finish", {{ name }}}
        {{ name }}
      end
    end
  end

  logged_tool ReadA, "read_a"
  logged_tool ReadB, "read_b"
  logged_tool Click, "click", alone: true
  logged_tool Type, "type", alone: true
  logged_tool ApproveClick, "approve_click", alone: true, approval: true

  logged_tool ApproveRead, "approve_read", approval: true

  class SubClick < Click
  end

  class Wait < CrystalLLM::Tool
    exclusive

    def self.tool_name : String
      "wait"
    end

    def execute
      CrystalLLM::Task.new
    end

    def resume(task : CrystalLLM::Task, arguments : Hash(String, JSON::Any))
      ChatExclusiveToolsSpec.finished? ? "waited" : task
    end
  end

  # A state that logs each call as the chat tells it the call starts.
  class StartedState < CrystalLLM::Chat::ToolCallState
    def started(tool_call : CrystalLLM::ToolCall) : Nil
      ChatExclusiveToolsSpec.log << {"started", tool_call.name}
    end
  end

  def self.chat : CrystalLLM::Chat
    ChatSpec.scripted_chat.with_tools(ReadA, ReadB, Click, Type).with_tool_options(concurrency: :fibers)
  end

  def self.calls(*names : String) : CrystalLLM::Message
    tool_calls = names.to_a.map_with_index { |name, index| CrystalLLM::ToolCall.new(id: "call_#{index}", name: name) }
    CrystalLLM::Message.new(role: :assistant, content: "", tool_calls: tool_calls)
  end

  def self.answer : CrystalLLM::Message
    CrystalLLM::Message.new(role: :assistant, content: "done", input_tokens: 1, output_tokens: 1)
  end

  def self.overlapping?(events : Array({String, String}), first : String, second : String) : Bool
    running = [] of String
    events.each do |(event, name)|
      event == "start" ? running << name : running.delete(name)
      return true if running.includes?(first) && running.includes?(second)
    end
    false
  end
end

describe CrystalLLM::Chat do
  before_each { ChatExclusiveToolsSpec.log.clear }

  it "declares a tool exclusive on its class and its instances" do
    ChatExclusiveToolsSpec::Click.exclusive?.should be_true
    ChatExclusiveToolsSpec::Click.new.exclusive?.should be_true
    ChatExclusiveToolsSpec::ReadA.exclusive?.should be_false
  end

  it "keeps the declaration in subclasses" do
    ChatExclusiveToolsSpec::SubClick.exclusive?.should be_true
  end

  context "with fibers" do
    it "runs exclusive tools by themselves and the others in parallel" do
      ChatSpec.script(ChatExclusiveToolsSpec.calls("read_a", "read_b", "click", "type"), ChatExclusiveToolsSpec.answer)

      ChatExclusiveToolsSpec.chat.ask("Go")

      log = ChatExclusiveToolsSpec.log
      ChatExclusiveToolsSpec.overlapping?(log, "read_a", "read_b").should be_true
      ChatExclusiveToolsSpec.overlapping?(log, "click", "type").should be_false
      %w[read_a read_b].each { |other| ChatExclusiveToolsSpec.overlapping?(log, "click", other).should be_false }
      log.index!({"start", "click"}).should be > log.index!({"finish", "read_b"})
    end

    it "tells the chat's tool call state as each call starts, after the one before it finished" do
      ChatSpec.script(ChatExclusiveToolsSpec.calls("click", "type"), ChatExclusiveToolsSpec.answer)
      chat = ChatExclusiveToolsSpec.chat
      chat.tool_call_state = ChatExclusiveToolsSpec::StartedState.new

      chat.ask("Go")

      log = ChatExclusiveToolsSpec.log
      log.index!({"started", "click"}).should be < log.index!({"start", "click"})
      log.index!({"started", "type"}).should be > log.index!({"finish", "click"})
    end

    it "keeps the order the model gave around an exclusive call" do
      ChatSpec.script(ChatExclusiveToolsSpec.calls("read_a", "click", "read_b"), ChatExclusiveToolsSpec.answer)
      chat = ChatExclusiveToolsSpec.chat

      chat.ask("Go")

      log = ChatExclusiveToolsSpec.log
      log.index!({"start", "click"}).should be > log.index!({"finish", "read_a"})
      log.index!({"start", "read_b"}).should be > log.index!({"finish", "click"})
      chat.messages.select(&.tool_result?).map(&.content).should eq(%w[read_a click read_b])
    end

    it "holds the calls after an exclusive call that waits for approval" do
      ChatSpec.script(ChatExclusiveToolsSpec.calls("read_a", "approve_click", "read_b"), ChatExclusiveToolsSpec.answer)
      chat = ChatExclusiveToolsSpec.chat.with_tools(ChatExclusiveToolsSpec::ApproveClick)

      chat.ask("Go")

      (chat.waiting? && chat.pending_questions.any?(&.approval?)).should be_true
      chat.messages.select(&.tool_result?).map(&.content).should eq(%w[read_a])

      chat.approve(chat.pending_questions.find!(&.approval?))
      chat.complete

      chat.messages.select(&.tool_result?).map(&.content).should eq(%w[read_a approve_click read_b])
    end

    it "holds the calls after an exclusive call that waits for an earlier approval" do
      ChatSpec.script(ChatExclusiveToolsSpec.calls("read_a", "approve_read", "click", "read_b"),
        ChatExclusiveToolsSpec.answer)
      chat = ChatExclusiveToolsSpec.chat.with_tools(ChatExclusiveToolsSpec::ApproveRead)

      chat.ask("Go")

      (chat.waiting? && chat.pending_questions.any?(&.approval?)).should be_true
      chat.messages.select(&.tool_result?).map(&.content).should eq(%w[read_a])

      chat.approve(chat.pending_questions.find!(&.approval?))
      chat.complete

      chat.messages.select(&.tool_result?).map(&.content).should eq(%w[read_a approve_read click read_b])
    end

    it "holds the calls after an exclusive call that paused on a task" do
      ChatExclusiveToolsSpec.finished = false
      ChatSpec.script(ChatExclusiveToolsSpec.calls("read_a", "wait", "read_b"), ChatExclusiveToolsSpec.answer)
      chat = ChatExclusiveToolsSpec.chat.with_tools(ChatExclusiveToolsSpec::Wait)

      chat.ask("Go")

      chat.waiting?.should be_true
      chat.messages.select(&.tool_result?).map(&.content).should eq(%w[read_a])

      ChatExclusiveToolsSpec.finished = true
      chat.complete

      chat.messages.select(&.tool_result?).map(&.content).should eq(%w[read_a waited read_b])
    end
  end
end
