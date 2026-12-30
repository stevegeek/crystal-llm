# ported from spec/ruby_llm/agent_instrumentation_spec.rb @ ruby_llm 2.3.0.
# ruby_llm stubs `provider.complete` on each chat; here every chat runs on
# the scripted provider (`ChatSpec.script`), which answers the calls of all
# chats in order, and events are recorded by a CaptureInstrumenter. The
# agents, tools, and subagent ruby_llm defines with `stub_const` are
# top-level classes of this file; the agent that "carries the agent
# description" is a class of its own, so the description does not stay on
# the agent the other examples use. Ruby's `Fiber.new` inherits the fiber
# storage of the run that creates it: here the tool captures it
# (`Support::FiberStorage.snapshot`) and the later turn runs in a spawned
# fiber that inherits it.
# Not ported:
# - "reports an agent without a class name as an agent event without a
#   name": every Crystal class has a name.

require "./spec_helper"
require "./support/chat_helpers"

private MODEL = "scripted-1"

private class InstrumentedLookup < CrystalLLM::Tool
  description "Looks something up"

  def execute
    "found"
  end
end

private class InstrumentedAgent < CrystalLLM::Agent
  model "scripted-1"
  tools InstrumentedLookup
end

private class InstrumentedDescribedAgent < CrystalLLM::Agent
  model "scripted-1"
  tools InstrumentedLookup
end

private class InstrumentedPlainAgent < CrystalLLM::Agent
  model "scripted-1"
end

private class InstrumentedSubagent < CrystalLLM::Agent
  model "scripted-1"
end

private class InstrumentedDelegate < CrystalLLM::Tool
  description "Delegates"
  class_property! subagent : InstrumentedSubagent

  def execute
    InstrumentedDelegate.subagent.ask("Help").content
  end
end

private class InstrumentedScheduler < CrystalLLM::Tool
  description "Schedules a follow-up"
  class_property! agent : InstrumentedAgent
  class_property follow_up : Proc(Nil)? = nil

  def execute
    snapshot = CrystalLLM::Support::FiberStorage.snapshot
    agent = InstrumentedScheduler.agent
    InstrumentedScheduler.follow_up = -> do
      done = Channel(Nil).new
      spawn do
        CrystalLLM::Support::FiberStorage.inherit(snapshot) { agent.ask("Follow up") }
        done.send(nil)
      end
      done.receive
    end
    "scheduled"
  end
end

private def reply(content = "done") : CrystalLLM::Message
  CrystalLLM::Message.new(role: :assistant, content: content, model: MODEL, input_tokens: 1, output_tokens: 1)
end

private def tool_request : CrystalLLM::Message
  call = CrystalLLM::ToolCall.new(id: "call_1", name: "instrumented_lookup")
  CrystalLLM::Message.new(role: :assistant, content: nil, model: MODEL, tool_calls: [call])
end

private def stub_replies(*replies : CrystalLLM::Message) : Nil
  ChatSpec::Scripted.replies = replies.to_a.map(&.as(ChatSpec::Reply))
end

private def instrumenter : CaptureInstrumenter
  CrystalLLM.config.instrumenter.as(CaptureInstrumenter)
end

private def events(name : String) : Array(CrystalLLM::Support::Instrumentation::Payload)
  instrumenter.events.compact_map { |(event, payload)| payload if event == name }
end

describe CrystalLLM::Agent do
  before_each do
    ChatSpec.script
    CrystalLLM.config.instrumenter = CaptureInstrumenter.new
  end

  it "wraps each turn of an agent in one agent event, however many moves it takes" do
    agent = InstrumentedAgent.new
    stub_replies(tool_request, reply, reply)

    agent.ask("Look it up")
    agent.ask("Thanks")

    events("agent.crystal_llm").size.should eq(2)
    events("agent.crystal_llm").each do |payload|
      payload["agent_name"].should eq("InstrumentedAgent")
      payload["chat"].as(CrystalLLM::Chat).should be(agent.chat)
    end
    events("chat.crystal_llm").size.should eq(3)
    events("chat.crystal_llm").each { |payload| payload["agent_name"]?.should eq("InstrumentedAgent") }
    events("tool_call.crystal_llm").size.should eq(1)
    events("tool_call.crystal_llm").first["agent_name"]?.should eq("InstrumentedAgent")
  end

  it "finishes the agent event after the chat and tool events of its run" do
    agent = InstrumentedAgent.new
    stub_replies(tool_request, reply)

    agent.ask("Look it up")

    instrumenter.events.map(&.first).select(/\A(agent|chat|tool_call)\./)
      .should eq(%w[chat.crystal_llm tool_call.crystal_llm chat.crystal_llm agent.crystal_llm])
  end

  it "opens one agent event for each operation called on its own" do
    chat = InstrumentedAgent.chat
    stub_replies(tool_request, reply)

    chat.ask_later("Look it up")
    chat.generate
    chat.run_tools
    chat.step

    events("agent.crystal_llm").size.should eq(3)
  end

  it "opens a nested agent event for a subagent run inside a tool" do
    InstrumentedDelegate.subagent = InstrumentedSubagent.new
    agent = InstrumentedAgent.new
    agent.with_tools(InstrumentedDelegate)
    call = CrystalLLM::ToolCall.new(id: "call_2", name: "instrumented_delegate")
    delegation = CrystalLLM::Message.new(role: :assistant, content: nil, model: MODEL, tool_calls: [call])
    stub_replies(delegation, reply("sub"), reply)

    agent.ask("Delegate it")

    events("agent.crystal_llm").map(&.["agent_name"]).should eq(%w[InstrumentedSubagent InstrumentedAgent])
    events("tool_call.crystal_llm").first["agent_name"]?.should eq("InstrumentedAgent")
  end

  it "carries the agent description when the agent has one" do
    InstrumentedDescribedAgent.description "Looks things up"
    agent = InstrumentedDescribedAgent.new
    stub_replies(reply, reply)

    agent.ask("Hello")
    InstrumentedPlainAgent.new.tap(&.ask("Hello"))

    first, second = events("agent.crystal_llm")
    first["agent_description"]?.should eq("Looks things up")
    second.has_key?("agent_description").should be_false
  end

  it "opens an agent event for a later turn from a fiber the run created" do
    agent = InstrumentedAgent.new
    InstrumentedScheduler.agent = agent
    agent.with_tools(InstrumentedScheduler)
    call = CrystalLLM::ToolCall.new(id: "call_3", name: "instrumented_scheduler")
    schedule = CrystalLLM::Message.new(role: :assistant, content: nil, model: MODEL, tool_calls: [call])
    stub_replies(schedule, reply, reply)

    agent.ask("Schedule it")
    InstrumentedScheduler.follow_up.not_nil!.call

    events("agent.crystal_llm").size.should eq(2)
  end

  it "carries the workflow fields" do
    agent = InstrumentedAgent.new
    stub_replies(reply)

    CrystalLLM.workflow("support") { agent.ask("Hello") }

    events("agent.crystal_llm").first["workflow_name"]?.should eq("support")
  end

  it "leaves chats without an agent out of agent events" do
    chat = CrystalLLM.chat(model: MODEL)
    stub_replies(reply)

    chat.ask("Hello")

    events("agent.crystal_llm").should be_empty
    events("chat.crystal_llm").first.has_key?("agent_name").should be_false
  end
end
