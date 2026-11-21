# ported from spec/ruby_llm/chat_around_tool_call_spec.rb @ ruby_llm 2.2.3.
# ruby_llm stubs `provider.complete`; these examples script the provider
# instead. `Fiber[key]` is a `Support::FiberLocal`. Crystal runs concurrent
# tools in fibers only, so the "threads" contexts are not ported. The agents
# declare "scripted-1" and a typed `account : String?` input (a nil JSON::Any
# input would be truthy); a block that takes only `&run` is a block that
# takes nothing and calls `run`, the callback's parameter.

require "./spec_helper"
require "./support/chat_helpers"

module ChatAroundToolCallSpec
  TENANT = CrystalLLM::Support::FiberLocal(String).new

  class First < CrystalLLM::Tool
    def self.tool_name : String
      "first"
    end

    def execute
      TENANT.get.to_s
    end
  end

  class Second < CrystalLLM::Tool
    def self.tool_name : String
      "second"
    end

    def execute
      TENANT.get.to_s
    end
  end

  class FiberTool < CrystalLLM::Tool
    def self.tool_name : String
      "fiber"
    end

    def execute
      Fiber.current.object_id.to_s
    end
  end

  def self.calls(*names : String) : CrystalLLM::Message
    tool_calls = names.map_with_index do |name, index|
      CrystalLLM::ToolCall.new(id: "call_#{index}", name: name)
    end
    CrystalLLM::Message.new(role: :assistant, content: "", tool_calls: tool_calls.to_a)
  end

  def self.answer : CrystalLLM::Message
    CrystalLLM::Message.new(role: :assistant, content: "done", input_tokens: 1, output_tokens: 1)
  end

  def self.results(chat : CrystalLLM::Chat) : Array(String?)
    chat.messages.select(&.tool_result?).map(&.content)
  end

  def self.with_fiber_value(value : String, &)
    TENANT.with(value) { yield }
  end

  class MethodAgent < CrystalLLM::Agent
    model "scripted-1"
    tools First
    inputs account : String?
    around_tool_call :in_tenant

    private def in_tenant(_call, &)
      TENANT.set(account)
      yield
    ensure
      TENANT.set(nil)
    end
  end

  class BlockAgent < CrystalLLM::Agent
    model "scripted-1"
    tools First
    inputs account : String?
    around_tool_call do |_call, run|
      TENANT.set(account)
      run.call
    end
  end

  class RunOnlyAgent < CrystalLLM::Agent
    model "scripted-1"
    tools First
    inputs account : String?
    around_tool_call do
      TENANT.set(account)
      run.call
    end
  end

  class ConditionalAgent < CrystalLLM::Agent
    model "scripted-1"
    tools First
    inputs account : String?
    around_tool_call(if: -> { account }) do |_call, run|
      TENANT.set("set")
      run.call
    end
  end

  # Scripts the model to call "first", asks the agent the block builds, and
  # returns the tool results.
  def self.ask(& : -> CrystalLLM::Agent) : Array(String?)
    ChatSpec.script(calls("first"), answer)
    agent = yield
    agent.ask("Go")
    agent.chat.messages.select(&.tool_result?).map(&.content)
  end
end

describe CrystalLLM::Chat do
  [nil, :fibers].each do |mode|
    context "with #{mode || "sequential"} tool calls" do
      it "runs each tool inside the block, where state it sets reaches the tool" do
        ChatSpec.script(ChatAroundToolCallSpec.calls("first", "second"), ChatAroundToolCallSpec.answer)
        chat = ChatSpec.scripted_chat
          .with_tools(ChatAroundToolCallSpec::First, ChatAroundToolCallSpec::Second)
          .with_tool_options(concurrency: mode)
        chat.around_tool_call { |call, run| ChatAroundToolCallSpec.with_fiber_value("acme:#{call.name}") { run.call } }

        chat.ask("Go")

        ChatAroundToolCallSpec.results(chat).compact.sort.should eq(%w[acme:first acme:second])
      end

      it "runs the block in the fiber that runs the tool" do
        fibers = [] of String
        lock = Mutex.new
        ChatSpec.script(ChatAroundToolCallSpec.calls("fiber", "fiber"), ChatAroundToolCallSpec.answer)
        chat = ChatSpec.scripted_chat.with_tools(ChatAroundToolCallSpec::FiberTool)
          .with_tool_options(concurrency: mode)
        chat.around_tool_call do |_call, run|
          lock.synchronize { fibers << Fiber.current.object_id.to_s }
          run.call
        end

        chat.ask("Go")

        tool_fibers = chat.messages.select(&.tool_result?).compact_map(&.content)
        fibers.sort.should eq(tool_fibers.sort)
      end
    end
  end

  context "with one tool call" do
    it "nests several blocks, the first registered outermost" do
      order = [] of String
      ChatSpec.script(ChatAroundToolCallSpec.calls("first"), ChatAroundToolCallSpec.answer)
      chat = ChatSpec.scripted_chat.with_tools(ChatAroundToolCallSpec::First)
      chat.around_tool_call do |_call, run|
        order << "outer_before"
        run.call
        order << "outer_after"
      end
      chat.around_tool_call do |_call, run|
        order << "inner_before"
        run.call
        order << "inner_after"
      end
      chat.before_tool_call { order << "before" }
      chat.after_tool_result { order << "after" }

      chat.ask("Go")

      order.should eq(%w[before outer_before inner_before inner_after outer_after after])
    end

    it "returns the tool result from run and keeps it whatever the block returns" do
      returned = nil.as(CrystalLLM::Chat::ToolOutcome?)
      ChatSpec.script(ChatAroundToolCallSpec.calls("first"), ChatAroundToolCallSpec.answer)
      chat = ChatSpec.scripted_chat.with_tools(ChatAroundToolCallSpec::First)
      chat.around_tool_call do |_call, run|
        returned = ChatAroundToolCallSpec.with_fiber_value("acme") { run.call }
        :ignored
      end

      chat.ask("Go")

      returned.should eq("acme")
      ChatAroundToolCallSpec.results(chat).should eq(["acme"])
    end

    it "returns the skipped call error from run to an outer block" do
      returned = nil.as(CrystalLLM::Chat::ToolOutcome?)
      ChatSpec.script(ChatAroundToolCallSpec.calls("first"), ChatAroundToolCallSpec.answer)
      chat = ChatSpec.scripted_chat.with_tools(ChatAroundToolCallSpec::First)
      chat.around_tool_call { |_call, run| returned = run.call }
      chat.around_tool_call { |_call, _run| nil }

      chat.ask("Go")

      returned.should eq(JSON.parse(%({"error": "The first call did not run."})))
    end

    it "skips the tool and tells the model when a block does not run it" do
      entered = false
      ChatSpec.script(ChatAroundToolCallSpec.calls("first"), ChatAroundToolCallSpec.answer)
      chat = ChatSpec.scripted_chat.with_tools(ChatAroundToolCallSpec::First)
      chat.around_tool_call { |_call, _run| entered = true }

      chat.ask("Go")

      entered.should be_true
      ChatAroundToolCallSpec.results(chat).first.not_nil!.should contain("did not run")
    end
  end

  describe "the Agent macro" do
    after_each { ChatAroundToolCallSpec::TENANT.set(nil) }

    it "runs a method that yields to the tool, on the agent" do
      ChatAroundToolCallSpec.ask { ChatAroundToolCallSpec::MethodAgent.new(account: "acme") }.should eq(["acme"])
    end

    it "runs a block on the agent, given the tool as &run" do
      ChatAroundToolCallSpec.ask { ChatAroundToolCallSpec::BlockAgent.new(account: "globex") }.should eq(["globex"])
    end

    it "runs a block that takes only &run" do
      ChatAroundToolCallSpec.ask { ChatAroundToolCallSpec::RunOnlyAgent.new(account: "initech") }.should eq(["initech"])
    end

    it "runs the tool without the callback when a condition skips it" do
      ChatAroundToolCallSpec.ask { ChatAroundToolCallSpec::ConditionalAgent.new(account: nil) }.should eq([""])
    end
  end
end
