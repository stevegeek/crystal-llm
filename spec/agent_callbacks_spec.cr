# ported from spec/ruby_llm/agent_callbacks_spec.rb @ ruby_llm 2.3.0.
# ruby_llm stubs `provider.complete`; these examples script the provider
# instead. Callbacks are declared when a class is defined, so each example
# has its own agent class, and the events go to a class-level list. The
# `if: :loud` input is a Bool, since a JSON input is always truthy. Not
# ported: "refuses a callback with both a method name and a block, or
# neither, and unknown options" (compile errors here).

require "./spec_helper"
require "./support/chat_helpers"

module AgentCallbacksSpec
  def self.answer(content = "Done") : CrystalLLM::Message
    CrystalLLM::Message.new(role: :assistant, content: content, input_tokens: 1, output_tokens: 1)
  end

  class_getter events = [] of String

  class Remembering < CrystalLLM::Agent
    model "scripted-1"
    after_message :remember

    def seen : Array(String?)
      @seen ||= [] of String?
    end

    private def remember(message)
      seen << message.content
    end
  end

  class BlockAndTick < CrystalLLM::Agent
    model "scripted-1"
    before_message { AgentCallbacksSpec.events << "before #{self.class}" }
    after_message :tick

    def tick
      AgentCallbacksSpec.events << "tick"
    end
  end

  class Guarded < CrystalLLM::Agent
    model "scripted-1"
    inputs loud : Bool

    after_message(if: :loud) { |message| AgentCallbacksSpec.events << "if #{message.content}" }
    after_message(unless: -> { loud }) { |message| AgentCallbacksSpec.events << "unless #{message.content}" }
    after_message(if: ->(message) { message.content == "Skip" }) { AgentCallbacksSpec.events << "never" }
  end

  class Echo < CrystalLLM::Tool
    description "Echoes"

    def name : String
      "echo"
    end

    def execute
      "echoed"
    end
  end

  class ToolHooks < CrystalLLM::Agent
    model "scripted-1"
    tools Echo
    before_tool_call { |call| AgentCallbacksSpec.events << "call #{call.name}" }
    after_tool_result { |result| AgentCallbacksSpec.events << "result #{result}" }
  end

  class Parent < CrystalLLM::Agent
    model "scripted-1"
    after_message { AgentCallbacksSpec.events << "parent" }
  end

  class Child < Parent
    after_message { AgentCallbacksSpec.events << "child" }
  end

  class Recording < CrystalLLM::Agent
    model "scripted-1"
    after_message :record

    def record(message)
      AgentCallbacksSpec.events << "#{self.class} #{message.content}"
    end
  end

  class Rewrapped < CrystalLLM::Agent
    model "scripted-1"
    inputs :name
    after_message { AgentCallbacksSpec.events << name.as_s }
  end

  class Copied < CrystalLLM::Agent
    model "scripted-1"
    inputs :name
    after_message { AgentCallbacksSpec.events << name.as_s }
  end
end

describe CrystalLLM::Agent do
  before_each { AgentCallbacksSpec.events.clear }

  it "runs a method named in a callback macro on the agent, with the callback arguments" do
    ChatSpec.script(AgentCallbacksSpec.answer("Hello"))
    agent = AgentCallbacksSpec::Remembering.new

    agent.ask("Hi")

    agent.seen.should eq(["Hello"])
  end

  it "runs a block in the agent, and a method that takes no arguments" do
    ChatSpec.script(AgentCallbacksSpec.answer)
    agent = AgentCallbacksSpec::BlockAndTick.new

    agent.ask("Hi")

    AgentCallbacksSpec.events.should eq(["before AgentCallbacksSpec::BlockAndTick", "tick"])
  end

  it "guards a callback with if: and unless:, as a method name or a block" do
    ChatSpec.script(AgentCallbacksSpec.answer("A"), AgentCallbacksSpec.answer("B"))
    loud = AgentCallbacksSpec::Guarded.new(loud: true)
    quiet = AgentCallbacksSpec::Guarded.new(loud: false)

    loud.ask("Hi")
    quiet.ask("Hi")

    AgentCallbacksSpec.events.should eq(["if A", "unless B"])
  end

  it "covers the tool hooks" do
    call = CrystalLLM::ToolCall.new(id: "call_1", name: "echo", arguments: {} of String => JSON::Any)
    ChatSpec.script(CrystalLLM::Message.new(role: :assistant, content: "", tool_calls: [call]),
      AgentCallbacksSpec.answer)
    agent = AgentCallbacksSpec::ToolHooks.new

    agent.ask("Echo")

    AgentCallbacksSpec.events.should eq(["call echo", "result echoed"])
  end

  it "inherits callbacks, and keeps a subclass callback to the subclass" do
    ChatSpec.script(AgentCallbacksSpec.answer, AgentCallbacksSpec.answer)
    parent_agent = AgentCallbacksSpec::Parent.new
    child_agent = AgentCallbacksSpec::Child.new

    parent_agent.ask("Hi")
    child_agent.ask("Hi")

    AgentCallbacksSpec.events.should eq(%w[parent parent child])
  end

  it "applies callbacks to a chat the agent builds with ::chat" do
    ChatSpec.script(AgentCallbacksSpec.answer("Hello"))
    chat = AgentCallbacksSpec::Recording.chat

    chat.ask("Hi")

    AgentCallbacksSpec.events.should eq(["AgentCallbacksSpec::Recording Hello"])
  end

  it "registers callbacks once when an agent wraps a chat it already configured, on the newest agent" do
    ChatSpec.script(AgentCallbacksSpec.answer)
    chat = AgentCallbacksSpec::Rewrapped.chat(name: "first")
    agent = AgentCallbacksSpec::Rewrapped.new(chat: chat, name: "second")

    agent.ask("Hi")

    AgentCallbacksSpec.events.should eq(["second"])
  end

  it "leaves the original chat on its own agent when a copy is configured again" do
    ChatSpec.script(AgentCallbacksSpec.answer)
    chat = AgentCallbacksSpec::Copied.chat(name: "first")
    AgentCallbacksSpec::Copied.new(chat: chat.dup, name: "second")

    chat.ask("Hi")

    AgentCallbacksSpec.events.should eq(["first"])
  end

  it "runs the callbacks of a copied chat on the agent that took the copy over" do
    ChatSpec.script(AgentCallbacksSpec.answer)
    chat = AgentCallbacksSpec::Copied.chat(name: "first")
    branch = AgentCallbacksSpec::Copied.new(chat: chat.dup.dup, name: "second")

    branch.ask("Hi")

    AgentCallbacksSpec.events.should eq(["second"])
  end
end
