# ported from spec/ruby_llm/chat_tool_calls_cap_spec.rb @ ruby_llm 2.2.3
# Not ported: "refuses 1.5" and "refuses true" (`calls:` takes a String,
# Symbol, or Int, so these are compile errors in Crystal). The agent runs on
# "scripted-1" where ruby_llm's runs on an Anthropic model, and is a
# top-level private class, as ruby_llm names it with `stub_const`.

require "./spec_helper"
require "./support/chat_helpers"

module ChatToolCallsCapSpec
  class_property executions = [] of String

  class Lookup < CrystalLLM::Tool
    def self.tool_name : String
      "lookup"
    end

    def execute
      ChatToolCallsCapSpec.executions << "lookup"
      "found"
    end
  end

  class Charge < CrystalLLM::Tool
    requires_approval

    def self.tool_name : String
      "charge"
    end

    def execute
      ChatToolCallsCapSpec.executions << "charge"
      "charged"
    end
  end

  # A state that records the decisions it is asked to keep.
  class DecisionRecordingState < CrystalLLM::Chat::ToolCallState
    getter recorded = [] of {String?, Bool}

    def record_decision(id : String?, decision : Bool) : Bool
      @recorded << {id, decision}
      super
    end
  end

  # A state that records the claims it is asked for.
  class ClaimRecordingState < CrystalLLM::Chat::ToolCallState
    getter claims = [] of {Array(String?), Array(String?)}

    def claim(requested : Array(String?), *, executing : Array(String?) = [] of String?,
              & : -> Hash(CrystalLLM::ToolCall, Int32 | Float64)) : Array(String?)
      @claims << {requested, executing}
      super(requested, executing: executing) { yield }
    end
  end

  def self.chat : CrystalLLM::Chat
    ChatSpec.scripted_chat.with_tools(Lookup, Charge)
  end

  def self.calls(*names : String) : CrystalLLM::Message
    calls(names.to_a)
  end

  def self.calls(names : Array(String)) : CrystalLLM::Message
    tool_calls = names.map_with_index { |name, index| CrystalLLM::ToolCall.new(id: "call_#{index + 1}", name: name) }
    CrystalLLM::Message.new(role: :assistant, content: "", tool_calls: tool_calls)
  end

  def self.answer : CrystalLLM::Message
    CrystalLLM::Message.new(role: :assistant, content: "done", input_tokens: 1, output_tokens: 1)
  end

  def self.response_ids(chat : CrystalLLM::Chat) : Array(String?)
    chat.messages.find!(&.tool_call?).tool_calls.map(&.id)
  end

  def self.results(chat : CrystalLLM::Chat) : Array(String?)
    contents = chat.messages.select(&.tool_result?).to_h { |message| {message.tool_call_id, message.content} }
    response_ids(chat).map { |id| contents[id]? }
  end

  def self.capped_error(cap : Int32) : String
    {error: "This call didn't run: too many tool calls in one answer (#{cap} at most). " \
            "Continue step by step, a few calls at a time."}.to_json
  end

  def self.recorded_events(name : String) : Array(CrystalLLM::Support::Instrumentation::Payload)
    events = [] of CrystalLLM::Support::Instrumentation::Payload
    CrystalLLM.config.instrumenter = CrystalLLM::ProcInstrumenter.new do |event, payload|
      events << payload if event == name
    end
    events
  end

  def self.sole(items : Array(T)) : T forall T
    items.size.should eq(1)
    items.first
  end
end

private class CappedAgent < CrystalLLM::Agent
  model "scripted-1"
  tools ChatToolCallsCapSpec::Lookup
  tool_options calls: 2
end

describe CrystalLLM::Chat do
  before_each { ChatToolCallsCapSpec.executions.clear }

  describe "with_tool_options(calls:) with a number" do
    it "is off by default" do
      ChatSpec.script
      ChatSpec.scripted_chat.tool_options[:calls].should be_nil
    end

    it "keeps the cap beside the other options and returns the chat" do
      ChatSpec.script
      chat = ChatToolCallsCapSpec.chat

      chat.with_tool_options(rounds: 25, calls: 50).should be(chat)
      chat.tool_options[:rounds].should eq(25)
      chat.tool_options[:calls].should eq(50)
    end

    it "carries over to a copy of the chat" do
      ChatSpec.script
      ChatToolCallsCapSpec.chat.with_tool_options(calls: 50).dup.tool_options[:calls].should eq(50)
    end

    it "leaves the cap alone when another option changes" do
      ChatSpec.script
      chat = ChatToolCallsCapSpec.chat
      chat.with_tool_options(calls: 50).with_tool_options(rounds: 3)

      chat.tool_options[:calls].should eq(50)
    end

    it "replaces calls: :one, and is replaced by it" do
      ChatSpec.script(ChatToolCallsCapSpec.calls("lookup", "lookup", "lookup"), ChatToolCallsCapSpec.answer)
      chat = ChatToolCallsCapSpec.chat
      chat.with_tool_options(calls: :one).with_tool_options(calls: 2)
      chat.tool_options[:calls].should eq(2)

      chat.with_tool_options(calls: :one)
      chat.ask("Go")

      ChatToolCallsCapSpec.executions.should eq(%w[lookup lookup lookup])
    end

    it "keeps calls: 1 as calls: :one" do
      ChatSpec.script
      ChatToolCallsCapSpec.chat.with_tool_options(calls: 1).tool_options[:calls].should eq("one")
    end

    it "resets with nil" do
      ChatSpec.script(ChatToolCallsCapSpec.calls("lookup", "lookup", "lookup"), ChatToolCallsCapSpec.answer)
      chat = ChatToolCallsCapSpec.chat
      chat.with_tool_options(calls: 2).with_tool_options(calls: nil)

      chat.ask("Go")

      ChatToolCallsCapSpec.executions.should eq(%w[lookup lookup lookup])
      chat.tool_options[:calls].should be_nil
    end

    [0, -1, "25"].each do |value|
      it "refuses #{value.inspect}" do
        ChatSpec.script
        expect_raises(ArgumentError,
          "Invalid calls value: #{value.inspect}. Valid values are: :many, :one, or a positive integer") do
          ChatToolCallsCapSpec.chat.with_tool_options(calls: value)
        end
      end
    end

    it "keeps the options it had when it refuses a value" do
      ChatSpec.script
      chat = ChatToolCallsCapSpec.chat
      chat.with_tool_options(calls: 50)

      expect_raises(ArgumentError) { chat.with_tool_options(calls: 0) }
      chat.tool_options[:calls].should eq(50)
    end

    it "stays out of what the provider receives" do
      calls = ChatSpec.script(ChatToolCallsCapSpec.answer)

      ChatToolCallsCapSpec.chat.with_tool_options(calls: 2).ask("Go")

      calls.first.tool_prefs.should eq({"choice" => JSON::Any.new(nil), "calls" => JSON::Any.new(nil)})
    end
  end

  describe "the cap" do
    it "runs every call without one" do
      ChatSpec.script(ChatToolCallsCapSpec.calls(Array.new(40, "lookup")), ChatToolCallsCapSpec.answer)

      ChatToolCallsCapSpec.chat.ask("Go")

      ChatToolCallsCapSpec.executions.size.should eq(40)
    end

    it "asks for approval of every call without one" do
      ChatSpec.script(ChatToolCallsCapSpec.calls("lookup", "charge", "charge"), ChatToolCallsCapSpec.answer)
      chat = ChatToolCallsCapSpec.chat

      chat.ask("Go")

      chat.pending_questions.map(&.id).should eq(ChatToolCallsCapSpec.response_ids(chat).last(2))
    end

    it "runs the calls within it and answers the rest with an error, in the response order" do
      ChatSpec.script(ChatToolCallsCapSpec.calls("lookup", "lookup", "lookup"), ChatToolCallsCapSpec.answer)
      chat = ChatToolCallsCapSpec.chat.with_tool_options(calls: 2)

      chat.ask("Go").content.should eq("done")

      ChatToolCallsCapSpec.executions.should eq(%w[lookup lookup])
      ChatToolCallsCapSpec.results(chat).should eq(["found", "found", ChatToolCallsCapSpec.capped_error(2)])
    end

    it "sends the model a result for every call" do
      calls = ChatSpec.script(ChatToolCallsCapSpec.calls("lookup", "lookup", "lookup"), ChatToolCallsCapSpec.answer)
      chat = ChatToolCallsCapSpec.chat.with_tool_options(calls: 2)

      chat.ask("Go")

      sent = calls.last.messages
      sent.select(&.tool_result?).map(&.tool_call_id).should eq(ChatToolCallsCapSpec.response_ids(chat))
    end

    it "leaves a response within it alone" do
      ChatSpec.script(ChatToolCallsCapSpec.calls("lookup", "lookup", "lookup"), ChatToolCallsCapSpec.answer)
      chat = ChatToolCallsCapSpec.chat.with_tool_options(calls: 3)

      chat.ask("Go")

      ChatToolCallsCapSpec.executions.size.should eq(3)
      ChatToolCallsCapSpec.results(chat).should eq(%w[found found found])
    end

    it "runs no callbacks for a capped call but adds its message" do
      ChatSpec.script(ChatToolCallsCapSpec.calls("lookup", "lookup", "lookup"), ChatToolCallsCapSpec.answer)
      tools = [] of String?
      added = [] of String?
      started = 0
      chat = ChatToolCallsCapSpec.chat.with_tool_options(calls: 2)
        .before_tool_call { |call| tools << call.id }
        .before_message { started += 1 }
        .after_message { |message| added << message.tool_call_id if message.tool_result? }

      chat.ask("Go")

      tools.should eq(ChatToolCallsCapSpec.response_ids(chat).first(2))
      added.should eq(ChatToolCallsCapSpec.response_ids(chat))
      started.should eq(chat.messages.count { |message| message.role != "user" })
    end

    it "asks no question for an approval-required call past it" do
      ChatSpec.script(ChatToolCallsCapSpec.calls("lookup", "lookup", "charge"), ChatToolCallsCapSpec.answer)
      chat = ChatToolCallsCapSpec.chat.with_tool_options(calls: 2)

      chat.ask("Go").content.should eq("done")

      chat.waiting?.should be_false
      chat.pending_questions.should be_empty
      ChatToolCallsCapSpec.executions.should eq(%w[lookup lookup])
      ChatToolCallsCapSpec.results(chat).last.should eq(ChatToolCallsCapSpec.capped_error(2))
    end

    it "shows no question for a capped call before the tools run" do
      ChatSpec.script
      chat = ChatToolCallsCapSpec.chat.with_tool_options(calls: 2)
      chat.add_message(role: :user, content: "Go")
      chat.add_message(ChatToolCallsCapSpec.calls("lookup", "lookup", "charge"))

      chat.pending_questions.should be_empty
      chat.waiting?.should be_false
    end

    it "shows the question for a call within it before the tools run" do
      ChatSpec.script
      chat = ChatToolCallsCapSpec.chat.with_tool_options(calls: 2)
      chat.add_message(role: :user, content: "Go")
      chat.add_message(ChatToolCallsCapSpec.calls("charge", "lookup", "lookup"))

      chat.pending_questions.map(&.id).should eq(ChatToolCallsCapSpec.response_ids(chat).first(1))
    end

    it "stops answering capped calls once the chat is cancelled" do
      ChatSpec.script(ChatToolCallsCapSpec.calls("lookup", "lookup", "lookup"), ChatToolCallsCapSpec.answer)
      chat = ChatToolCallsCapSpec.chat.with_tool_options(calls: 2)
      chat.after_tool_result { chat.cancel if ChatToolCallsCapSpec.executions.size == 2 }

      expect_raises(CrystalLLM::CancelledError) { chat.ask("Go") }
      ChatToolCallsCapSpec.results(chat).last.should_not eq(ChatToolCallsCapSpec.capped_error(2))
    end

    it "records no denial for a capped call" do
      ChatSpec.script(ChatToolCallsCapSpec.calls("lookup", "lookup", "charge"), ChatToolCallsCapSpec.answer)
      chat = ChatToolCallsCapSpec.chat
      state = ChatToolCallsCapSpec::DecisionRecordingState.new
      chat.tool_call_state = state
      chat.with_tool_options(calls: 2)

      chat.ask("Go")

      state.recorded.should be_empty
      state.decision(chat.messages.find!(&.tool_call?).tool_calls.to_a.last).should be_nil
    end

    it "claims only the calls within it" do
      ChatSpec.script(ChatToolCallsCapSpec.calls("lookup", "lookup", "lookup"), ChatToolCallsCapSpec.answer)
      chat = ChatToolCallsCapSpec.chat
      state = ChatToolCallsCapSpec::ClaimRecordingState.new
      chat.tool_call_state = state
      chat.with_tool_options(calls: 2)

      chat.ask("Go")

      within = ChatToolCallsCapSpec.response_ids(chat).first(2)
      state.claims.should contain({within, within})
    end

    it "still asks for approval of a call within it" do
      ChatSpec.script(ChatToolCallsCapSpec.calls("charge", "lookup", "lookup"), ChatToolCallsCapSpec.answer)
      chat = ChatToolCallsCapSpec.chat.with_tool_options(calls: 2)

      chat.ask("Go")

      chat.waiting?.should be_true
      chat.pending_questions.map(&.id).should eq(ChatToolCallsCapSpec.response_ids(chat).first(1))
      ChatToolCallsCapSpec.results(chat).should eq([nil, "found", ChatToolCallsCapSpec.capped_error(2)])

      ChatToolCallsCapSpec.sole(chat.pending_questions).approve
      chat.complete.try(&.content).should eq("done")
      ChatToolCallsCapSpec.executions.should eq(%w[lookup charge])
    end

    it "counts each response on its own" do
      ChatSpec.script(ChatToolCallsCapSpec.calls("lookup", "lookup", "lookup"),
        ChatToolCallsCapSpec.calls("lookup", "lookup"), ChatToolCallsCapSpec.answer)
      chat = ChatToolCallsCapSpec.chat.with_tool_options(calls: 2)

      chat.ask("Go")

      ChatToolCallsCapSpec.executions.size.should eq(4)
    end
  end

  describe "the tool_calls_capped.crystal_llm event" do
    it "fires with the counts and the chat" do
      ChatSpec.script(ChatToolCallsCapSpec.calls("lookup", "lookup", "lookup", "lookup", "lookup"),
        ChatToolCallsCapSpec.answer)
      events = ChatToolCallsCapSpec.recorded_events("tool_calls_capped.crystal_llm")
      chat = ChatToolCallsCapSpec.chat.with_tool_options(calls: 2)

      chat.ask("Go")

      event = ChatToolCallsCapSpec.sole(events)
      event["chat"].as(CrystalLLM::Chat).should be(chat)
      event["provider"].should eq(chat.provider.slug)
      event["model"].should eq(chat.model.id)
      event["requested"].should eq(5)
      event["allowed"].should eq(2)
      event["capped"].should eq(3)
      event.has_key?("agent_name").should be_false
      event.has_key?("chat_id").should be_false
    end

    it "names the fallback that wrote the response" do
      response = ChatToolCallsCapSpec.calls("lookup", "lookup", "lookup").stood_in(model: "fallback-model",
        provider: "openai")
      ChatSpec.script(response, ChatToolCallsCapSpec.answer)
      events = ChatToolCallsCapSpec.recorded_events("tool_calls_capped.crystal_llm")
      chat = ChatToolCallsCapSpec.chat.with_tool_options(calls: 2)

      chat.ask("Go")

      event = ChatToolCallsCapSpec.sole(events)
      event["provider"].should eq("openai")
      event["model"].should eq("fallback-model")
    end

    it "fires after every capped call has its result" do
      ChatSpec.script(ChatToolCallsCapSpec.calls("lookup", "lookup", "lookup", "lookup"), ChatToolCallsCapSpec.answer)
      results_at_event = nil
      CrystalLLM.config.instrumenter = CrystalLLM::ProcInstrumenter.new do |name, payload|
        if name == "tool_calls_capped.crystal_llm"
          results_at_event = payload["chat"].as(CrystalLLM::Chat).messages.count(&.tool_result?)
        end
      end
      chat = ChatToolCallsCapSpec.chat.with_tool_options(calls: 2)

      chat.ask("Go")

      results_at_event.should eq(4)
    end

    it "fires once when a callback stopped the answers and complete finishes them" do
      ChatSpec.script(ChatToolCallsCapSpec.calls("lookup", "lookup", "lookup", "lookup"), ChatToolCallsCapSpec.answer)
      events = ChatToolCallsCapSpec.recorded_events("tool_calls_capped.crystal_llm")
      raised = false
      chat = ChatToolCallsCapSpec.chat.with_tool_options(calls: 2).after_message do |message|
        if message.tool_result? && message.content.to_s.includes?("didn't run") && !raised
          raised = true
          raise "boom"
        end
      end

      expect_raises(Exception, "boom") { chat.ask("Go") }
      chat.complete

      events.size.should eq(1)
      ChatToolCallsCapSpec.sole(events)["capped"].should eq(2)
    end

    it "fires when a callback raises on the last capped result" do
      ChatSpec.script(ChatToolCallsCapSpec.calls("lookup", "lookup", "lookup"), ChatToolCallsCapSpec.answer)
      events = ChatToolCallsCapSpec.recorded_events("tool_calls_capped.crystal_llm")
      chat = ChatToolCallsCapSpec.chat.with_tool_options(calls: 2).after_message do |message|
        raise "boom" if message.tool_result? && message.content.to_s.includes?("didn't run") && events.empty?
      end

      expect_raises(Exception, "boom") { chat.ask("Go") }
      chat.complete

      events.size.should eq(1)
      ChatToolCallsCapSpec.sole(events)["capped"].should eq(1)
    end

    it "does not fire within the cap" do
      ChatSpec.script(ChatToolCallsCapSpec.calls("lookup", "lookup"), ChatToolCallsCapSpec.answer)
      events = ChatToolCallsCapSpec.recorded_events("tool_calls_capped.crystal_llm")
      chat = ChatToolCallsCapSpec.chat.with_tool_options(calls: 2)

      chat.ask("Go")

      events.should be_empty
    end

    it "fires once, not again when the round continues after an approval" do
      ChatSpec.script(ChatToolCallsCapSpec.calls("charge", "lookup", "lookup"), ChatToolCallsCapSpec.answer)
      events = ChatToolCallsCapSpec.recorded_events("tool_calls_capped.crystal_llm")
      chat = ChatToolCallsCapSpec.chat.with_tool_options(calls: 2)

      chat.ask("Go")
      ChatToolCallsCapSpec.sole(chat.pending_questions).approve
      chat.complete

      events.size.should eq(1)
    end
  end

  describe "on an agent" do
    it "takes the cap through the macro" do
      ChatSpec.script(ChatToolCallsCapSpec.calls("lookup", "lookup", "lookup"), ChatToolCallsCapSpec.answer)
      agent = CappedAgent.new
      agent.tool_options[:calls].should eq(2)

      agent.ask("Go")

      ChatToolCallsCapSpec.executions.size.should eq(2)
      ChatToolCallsCapSpec.results(agent.chat).last.should eq(ChatToolCallsCapSpec.capped_error(2))
    end

    it "names the agent in the event" do
      ChatSpec.script(ChatToolCallsCapSpec.calls("lookup", "lookup", "lookup"), ChatToolCallsCapSpec.answer)
      events = ChatToolCallsCapSpec.recorded_events("tool_calls_capped.crystal_llm")
      agent = CappedAgent.new

      agent.ask("Go")

      event = ChatToolCallsCapSpec.sole(events)
      event["agent_name"].should eq("CappedAgent")
      event["requested"].should eq(3)
      event["allowed"].should eq(2)
      event["capped"].should eq(1)
    end
  end
end
