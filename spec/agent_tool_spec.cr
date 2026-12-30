# ported from spec/ruby_llm/agent_tool_spec.rb @ ruby_llm 2.3.0.
# ruby_llm stubs `provider.complete` on the calling chat and on each
# subagent's chat; here one scripted provider answers both in turn, and a
# subagent's replies record the owner and the messages of its request. The
# agents are file-private top-level classes, so their tools have the names
# upstream asserts; the agent that declares its own owner is a subclass
# declaring it, and the tools of the agent that stops to wait are set for
# each example. Not ported: "refuses an agent class without a name" (every
# Crystal class has one).

require "./spec_helper"
require "./support/chat_helpers"

private class Person
  include CrystalLLM::Accounting::Usage::Owner
  getter name : String

  def initialize(@name : String)
  end
end

private ALICE = Person.new("alice")
private HOUSE = Person.new("house")

private class ResearchAgent < CrystalLLM::Agent
  model "scripted-1"
  description "Researches a question and reports back"
  inputs :region
  instructions { "Research for #{region}." }
end

private class HouseResearchAgent < ResearchAgent
  owner HOUSE
end

private class RescuingResearchAgent < ResearchAgent
  rescue_from(CrystalLLM::RateLimitError) { "Research is busy" }
end

private class SearchingResearchAgent < ResearchAgent
  tools LookupOnceTool

  class_property ran = [] of String

  class LookupOnceTool < CrystalLLM::Tool
    def self.tool_name : String
      "lookup"
    end

    def execute
      SearchingResearchAgent.ran << "lookup"
    end
  end
end

private class PlainAgent < CrystalLLM::Agent
end

private class TaskAgent < CrystalLLM::Agent
  inputs :task
end

private module Billing
  class ResearchAgent < CrystalLLM::Agent
  end
end

private class LeadAgent < CrystalLLM::Agent
  model "scripted-1"
  tools ResearchAgent.to_tool(region: "US")
end

private class ClassToolLeadAgent < CrystalLLM::Agent
  model "scripted-1"
  tools ResearchAgent
end

private class WipeTool < CrystalLLM::Tool
  description "The wipe tool"
  requires_approval

  def name : String
    "wipe"
  end

  def execute
    "wiped"
  end
end

private class LookupTool < CrystalLLM::Tool
  description "The lookup tool"

  def name : String
    "lookup"
  end

  def execute
    ask("Which order?")
  end
end

private class RenderTool < CrystalLLM::Tool
  description "The render tool"

  def name : String
    "render"
  end

  def execute
    CrystalLLM::Task.new(status: :working)
  end
end

module AgentToolSpec
  alias Request = {CrystalLLM::Accounting::Usage::Owner?, Array(String)}

  class_getter sub_requests = [] of Request

  GUIDE = "https://rubyllm.com/agents/#subagents-that-wait-for-a-person"

  def self.answer(content : String) : CrystalLLM::Message
    CrystalLLM::Message.new(role: :assistant, content: content, input_tokens: 1, output_tokens: 1)
  end

  def self.calling(name : String, arguments : Hash(String, String), id : String = "call_1") : CrystalLLM::Message
    calling({id => {name, arguments}})
  end

  def self.calling(calls : Hash(String, {String, Hash(String, String)})) : CrystalLLM::Message
    tool_calls = calls.map do |id, (name, arguments)|
      CrystalLLM::ToolCall.new(id: id, name: name,
        arguments: arguments.transform_values { |value| JSON::Any.new(value) })
    end
    CrystalLLM::Message.new(role: :assistant, content: "", input_tokens: 1, output_tokens: 1, tool_calls: tool_calls)
  end

  # A subagent's reply: records who its request runs under and what it
  # sends, then answers with *reply*.
  def self.sub_answer(reply : CrystalLLM::Message = answer("Ruby 4.0 shipped in December.")) : ChatSpec::Reply
    Proc(ChatSpec::Call, CrystalLLM::Message).new do |call|
      sub_requests << {CrystalLLM::Accounting::Usage.owner, call.messages.map(&.content.to_s)}
      reply
    end
  end

  def self.parent_chat(*replies : ChatSpec::Reply) : {CrystalLLM::Chat, Array(ChatSpec::Call)}
    calls = ChatSpec.script(*replies)
    {ChatSpec.scripted_chat, calls}
  end
end

describe CrystalLLM::AgentTool do
  before_each { AgentToolSpec.sub_requests.clear }

  describe "Agent.to_tool" do
    it "names the tool after the agent, with its description, a task, and the inputs it was not given" do
      tool = ResearchAgent.to_tool

      tool.should be_a(CrystalLLM::AgentTool)
      tool.name.should eq("research_agent")
      tool.description.should eq("Researches a question and reports back")
      tool.parameters_schema.not_nil!["properties"].as_h.keys.should eq(%w[task region])
      tool.parameters_schema.not_nil!["required"].should eq(%w[task region])
      ResearchAgent.to_tool(region: "EU").parameters_schema.not_nil!["properties"].as_h.keys.should eq(%w[task])
    end

    it "describes an agent without a description by its name" do
      PlainAgent.to_tool.description.not_nil!.should contain("PlainAgent")
    end

    it "refuses an agent with an input named task, which the tool takes for the prompt" do
      expect_raises(ArgumentError, /task/) { TaskAgent.to_tool }
    end

    it "keeps the namespace in the name, so namespaced agents stay apart" do
      Billing::ResearchAgent.to_tool.name.should eq("billing_research_agent")
    end
  end

  it "runs a fresh agent on the task with the inputs, and returns its answer to the chat" do
    chat, _calls = AgentToolSpec.parent_chat(
      AgentToolSpec.calling("research_agent", {"task" => "What changed in Ruby 4.0?", "region" => "EU"}),
      AgentToolSpec.sub_answer,
      AgentToolSpec.answer("It shipped in December."))

    chat.with_tools(ResearchAgent).ask("Tell me about Ruby 4.0")

    AgentToolSpec.sub_requests.size.should eq(1)
    AgentToolSpec.sub_requests.first[1].should eq(["Research for EU.", "What changed in Ruby 4.0?"])
    chat.messages.find!(&.tool_result?).content.should eq("Ruby 4.0 shipped in December.")
    chat.messages.last.content.should eq("It shipped in December.")
  end

  it "returns an error the model can correct when it leaves out an input" do
    ChatSpec.script

    ResearchAgent.to_tool.call(task: "Look it up")
      .should eq(JSON.parse(%({"error": "Invalid tool arguments: missing keyword: region"})))
    AgentToolSpec.sub_requests.should be_empty
  end

  it "keeps an input given to to_tool when the model sends it again" do
    ChatSpec.script(AgentToolSpec.sub_answer)

    ResearchAgent.to_tool(region: "EU").call(task: "Look it up", region: "US", extra: "x")

    AgentToolSpec.sub_requests.size.should eq(1)
    AgentToolSpec.sub_requests.first[1].first.should eq("Research for EU.")
  end

  it "lets the model retry a call that left out an input" do
    chat, _calls = AgentToolSpec.parent_chat(
      AgentToolSpec.calling("research_agent", {"task" => "Look it up"}),
      AgentToolSpec.calling("research_agent", {"task" => "Look it up", "region" => "EU"}, id: "call_2"),
      AgentToolSpec.sub_answer, AgentToolSpec.answer("Done"))

    chat.with_tools(ResearchAgent).ask("Go")

    chat.messages.select(&.tool_result?).map(&.content)
      .should eq([%({"error":"Invalid tool arguments: missing keyword: region"}), "Ruby 4.0 shipped in December."])
    AgentToolSpec.sub_requests.map(&.[1]).should eq([["Research for EU.", "Look it up"]])
  end

  it "returns the value of a rescue_from handler of the agent" do
    ChatSpec.script(CrystalLLM::RateLimitError.new("slow down"))

    RescuingResearchAgent.to_tool(region: "EU").call(task: "Look it up").should eq("Research is busy")
  end

  it "runs under the owner of the chat that called it" do
    chat, _calls = AgentToolSpec.parent_chat(
      AgentToolSpec.calling("research_agent", {"task" => "Look it up", "region" => "EU"}),
      AgentToolSpec.sub_answer, AgentToolSpec.answer("Done"))

    chat.with_owner(ALICE).with_tools(ResearchAgent.to_tool).ask("Go")

    AgentToolSpec.sub_requests.size.should eq(1)
    AgentToolSpec.sub_requests.first[0].should be(ALICE)
  end

  it "runs under the owner of the calling chat even when the agent declares its own" do
    chat, _calls = AgentToolSpec.parent_chat(
      AgentToolSpec.calling("house_research_agent", {"task" => "Look it up", "region" => "EU"}),
      AgentToolSpec.sub_answer, AgentToolSpec.answer("Done"))

    chat.with_owner(ALICE).with_tools(HouseResearchAgent).ask("Go")

    AgentToolSpec.sub_requests.size.should eq(1)
    AgentToolSpec.sub_requests.first[0].should be(ALICE)
  end

  it "stops the agent at its next check when the chat that called it is cancelled" do
    chats = [] of CrystalLLM::Chat
    lookup = Proc(ChatSpec::Call, CrystalLLM::Message).new do |call|
      AgentToolSpec.sub_requests << {nil, call.messages.map(&.content.to_s)}
      chats.first.cancel
      AgentToolSpec.calling("lookup", {} of String => String)
    end
    chat, _calls = AgentToolSpec.parent_chat(
      AgentToolSpec.calling("searching_research_agent", {"task" => "Look it up", "region" => "EU"}),
      lookup, AgentToolSpec.sub_answer, AgentToolSpec.answer("Done"))
    chats << chat

    expect_raises(CrystalLLM::CancelledError) { chat.with_tools(SearchingResearchAgent).ask("Go") }
    AgentToolSpec.sub_requests.size.should eq(1)
    SearchingResearchAgent.ran.should be_empty
    chat.cancelled?.should be_false
    chat.messages.last.cancelled?.should be_true
  end

  it "goes wherever tools go, such as another agent" do
    ChatSpec.script(AgentToolSpec.calling("research_agent", {"task" => "Look it up"}),
      AgentToolSpec.sub_answer, AgentToolSpec.answer("Done"))
    agent = LeadAgent.new

    agent.ask("Go")

    agent.tools.keys.should eq(["research_agent"])
    AgentToolSpec.sub_requests.size.should eq(1)
    AgentToolSpec.sub_requests.first[1].first.should eq("Research for US.")
  end

  it "takes an agent class in tools, as well" do
    ChatSpec.script
    ClassToolLeadAgent.new.tools.keys.should eq(["research_agent"])
  end

  context "when the agent stops to wait" do
    after_each { ResearchAgent.declarations.tools = [] of CrystalLLM::Agent::DeclaredTool }

    it "raises for the developer, naming the agent and the approval, and the model never hears of it" do
      ResearchAgent.tools(WipeTool)
      chat, calls = AgentToolSpec.parent_chat(
        AgentToolSpec.calling("research_agent", {"task" => "Clean up", "region" => "EU"}),
        AgentToolSpec.sub_answer(AgentToolSpec.calling("wipe", {} of String => String, id: "sub_1")),
        AgentToolSpec.answer("All done"))

      expect_raises(CrystalLLM::ConfigurationError,
        "ResearchAgent stopped to wait for a person to approve wipe, but an agent " \
        "used as a tool has to finish within its call. To let it wait, give it a " \
        "chat of its own: #{AgentToolSpec::GUIDE}") do
        chat.with_tools(ResearchAgent).ask("Clean up")
      end
      (calls.size - AgentToolSpec.sub_requests.size).should eq(1)
      chat.messages.none?(&.tool_result?).should be_true
    end

    it "names the question a tool of the agent asks" do
      ResearchAgent.tools(LookupTool)
      chat, _calls = AgentToolSpec.parent_chat(
        AgentToolSpec.calling("research_agent", {"task" => "Clean up", "region" => "EU"}),
        AgentToolSpec.sub_answer(AgentToolSpec.calling("lookup", {} of String => String, id: "sub_1")),
        AgentToolSpec.answer("All done"))

      expect_raises(CrystalLLM::ConfigurationError,
        /\AResearchAgent stopped to wait for a person to answer lookup, but /) do
        chat.with_tools(ResearchAgent).ask("Clean up")
      end
    end

    it "names the task the agent waits on, and everything else it waits for" do
      ResearchAgent.tools(RenderTool, WipeTool)
      both = AgentToolSpec.calling({
        "sub_1" => {"render", {} of String => String},
        "sub_2" => {"wipe", {} of String => String},
      })
      chat, _calls = AgentToolSpec.parent_chat(
        AgentToolSpec.calling("research_agent", {"task" => "Clean up", "region" => "EU"}),
        AgentToolSpec.sub_answer(both),
        AgentToolSpec.answer("All done"))

      waits = "a person to approve wipe and the task of render"
      expect_raises(CrystalLLM::ConfigurationError, /\AResearchAgent stopped to wait for #{waits},/) do
        chat.with_tools(ResearchAgent).ask("Clean up")
      end
    end
  end
end
