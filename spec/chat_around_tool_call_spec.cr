# ported from spec/ruby_llm/chat_around_tool_call_spec.rb @ ruby_llm 2.3.0.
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

  class ReadOnlyAgent < CrystalLLM::Agent
    model "scripted-1"
    tools First
    inputs account : String?
    around_tool_call :read_only

    private def read_only(call, &)
      {error: "#{account} can't call #{call.name}."}
    end
  end

  class AnsweringAgent < CrystalLLM::Agent
    model "scripted-1"
    tools First
    inputs account : String?
    around_tool_call { |call, _run| "#{account} answered #{call.name}" }
  end

  # Fails the first time it runs.
  class Pay < CrystalLLM::Tool
    class_property runs = 0

    def self.tool_name : String
      "pay"
    end

    def execute
      Pay.runs += 1
      raise IO::Error.new("printer offline") if Pay.runs == 1

      "paid"
    end
  end

  # A chat that calls "pay" once.
  def self.paying_chat : CrystalLLM::Chat
    Pay.runs = 0
    ChatSpec.script(calls("pay"), answer)
    ChatSpec.scripted_chat.with_tools(Pay)
  end

  # A chat that calls "first" *times* times.
  def self.first_chat(times : Int32 = 1) : CrystalLLM::Chat
    ChatSpec.script(Array.new(times) { calls("first").as(ChatSpec::Reply) } << answer.as(ChatSpec::Reply))
    ChatSpec.scripted_chat.with_tools(First)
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

    it "skips the tool and tells the model when a block does not run it and returns nil" do
      entered = false
      chat = ChatAroundToolCallSpec.first_chat
      chat.around_tool_call do |_call, _run|
        entered = true
        nil
      end

      chat.ask("Go")

      entered.should be_true
      ChatAroundToolCallSpec.results(chat).should eq([{error: "The first call did not run."}.to_json])
    end

    it "gives the model what a block that does not run the tool returns" do
      seen = [] of CrystalLLM::Tool::Content
      chat = ChatAroundToolCallSpec.first_chat
      chat.around_tool_call { |call, _run| {error: "No #{call.name} today."} }
      chat.after_tool_result { |result| seen << result }

      chat.ask("Go")

      ChatAroundToolCallSpec.results(chat).should eq([{error: "No first today."}.to_json])
      seen.should eq([JSON.parse(%({"error": "No first today."}))])
    end

    it "takes a String, false, and an attachment from a block that does not run the tool" do
      note = CrystalLLM::Attachment.new(IO::Memory.new("hello"), filename: "note.txt")
      answers = ["cached", false, note] of String | Bool | CrystalLLM::Attachment
      chat = ChatAroundToolCallSpec.first_chat(3)
      chat.around_tool_call { |_call, _run| answers.shift }

      chat.ask("Go")

      tool_messages = chat.messages.select(&.tool_result?)
      tool_messages.map(&.content).should eq(["cached", "false", ""])
      tool_messages.last.attachments.map(&.filename).should eq(["note.txt"])
    end

    it "returns the result an inner block gave from run to an outer block, whose own value is ignored" do
      returned = nil.as(CrystalLLM::Chat::ToolOutcome?)
      chat = ChatAroundToolCallSpec.first_chat
      chat.around_tool_call do |_call, run|
        returned = run.call
        "outer"
      end
      chat.around_tool_call { |_call, _run| "inner" }

      chat.ask("Go")

      returned.should eq("inner")
      ChatAroundToolCallSpec.results(chat).should eq(["inner"])
    end

    it "keeps the result of a tool that ran when a block answers a later run" do
      answers = [nil, "inner"]
      chat = ChatAroundToolCallSpec.first_chat
      chat.around_tool_call { |_call, run| 2.times { run.call } }
      chat.around_tool_call { |_call, run| answers.shift || run.call }

      chat.ask("Go")

      answers.should be_empty
      ChatAroundToolCallSpec.results(chat).should eq([""])
    end

    it "sends a Task a block returns as text, without pausing the call" do
      task = CrystalLLM::Task.new(status: "working")
      chat = ChatAroundToolCallSpec.first_chat
      chat.around_tool_call { |_call, _run| task }

      chat.ask("Go")

      chat.waiting?.should be_false
      chat.pending_tasks.should be_empty
      ChatAroundToolCallSpec.results(chat).should eq([task.to_s])
    end

    it "never reaches an inner block when an outer block answers the call" do
      reached = false
      chat = ChatAroundToolCallSpec.first_chat
      chat.around_tool_call { |_call, _run| "outer" }
      chat.around_tool_call do |_call, run|
        reached = true
        run.call
      end

      chat.ask("Go")

      reached.should be_false
      ChatAroundToolCallSpec.results(chat).should eq(["outer"])
    end
  end

  [nil, 1].each do |workers|
    it "gives the model each block's answer with fibers#{" and one worker" if workers}" do
      ChatSpec.script(ChatAroundToolCallSpec.calls("first", "second"), ChatAroundToolCallSpec.answer)
      chat = ChatSpec.scripted_chat
        .with_tools(ChatAroundToolCallSpec::First, ChatAroundToolCallSpec::Second)
        .with_tool_options(concurrency: :fibers, workers: workers)
      chat.around_tool_call do |call, run|
        if call.name == "first"
          "answered first"
        else
          ChatAroundToolCallSpec.with_fiber_value("ran #{call.name}") { run.call }
        end
      end

      chat.ask("Go")

      ChatAroundToolCallSpec.results(chat).compact.sort.should eq(["answered first", "ran second"])
    end
  end

  context "with a tool that raises" do
    it "tells the model the error a block rescues" do
      chat = ChatAroundToolCallSpec.paying_chat
      chat.around_tool_call do |_call, run|
        run.call
      rescue IO::Error
        nil
      end

      chat.ask("Go")

      ChatAroundToolCallSpec.results(chat).should eq([{error: "printer offline"}.to_json])
      ChatAroundToolCallSpec::Pay.runs.should eq(1)
    end

    it "keeps the error when a block that rescues it returns a value" do
      chat = ChatAroundToolCallSpec.paying_chat
      chat.around_tool_call do |_call, run|
        run.call
      rescue IO::Error
        "ignored"
      end

      chat.ask("Go")

      ChatAroundToolCallSpec.results(chat).should eq([{error: "printer offline"}.to_json])
    end

    it "raises what a block lets through, with the call left unanswered" do
      chat = ChatAroundToolCallSpec.paying_chat
      chat.around_tool_call { |_call, run| run.call }

      expect_raises(IO::Error, "printer offline") { chat.ask("Go") }
      ChatAroundToolCallSpec.results(chat).should be_empty
    end

    it "runs the tool again when a block that rescues the error calls run again" do
      chat = ChatAroundToolCallSpec.paying_chat
      chat.around_tool_call do |_call, run|
        run.call
      rescue IO::Error
        run.call
      end

      chat.ask("Go")

      ChatAroundToolCallSpec.results(chat).should eq(["paid"])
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

    it "gives the model what a method that does not yield returns" do
      ChatAroundToolCallSpec.ask { ChatAroundToolCallSpec::ReadOnlyAgent.new(account: "acme") }
        .should eq([{error: "acme can't call first."}.to_json])
    end

    it "gives the model what a block that does not run the tool returns" do
      ChatAroundToolCallSpec.ask { ChatAroundToolCallSpec::AnsweringAgent.new(account: "acme") }
        .should eq(["acme answered first"])
    end

    it "runs the tool without the callback when a condition skips it" do
      ChatAroundToolCallSpec.ask { ChatAroundToolCallSpec::ConditionalAgent.new(account: nil) }.should eq([""])
    end
  end
end
