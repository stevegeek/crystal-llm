# ported from spec/ruby_llm/chat_loop_spec.rb @ ruby_llm 2.3.0. ruby_llm
# stubs `provider.complete`; these examples script the provider instead.
# The MCP::Prompt examples build a prompt of a server that is never
# contacted, where ruby_llm allocates one.

require "./spec_helper"
require "./support/chat_helpers"

module ChatLoopSpec
  class_property runs = [] of String
  class_property current : CrystalLLM::Chat? = nil

  class Echo < CrystalLLM::Tool
    description "Echoes the given text"
    parameter :text, description: "Text to echo"

    def self.tool_name : String
      "echo"
    end

    def execute(text : String)
      text
    end
  end

  class AttributedEcho < CrystalLLM::Tool
    description "Echoes the given text"
    parameter :text, description: "Text to echo"

    def self.tool_name : String
      "attributed_echo"
    end

    def execute(text : String, tool_call : CrystalLLM::ToolCall? = nil)
      "#{text} via #{tool_call.try(&.id)}"
    end
  end

  class Stop < CrystalLLM::Tool
    def self.tool_name : String
      "stop"
    end

    def execute
      ChatLoopSpec.runs << "stop"
      ChatLoopSpec.current.try(&.cancel)
      "stopped"
    end
  end

  class Gated < CrystalLLM::Tool
    requires_approval

    def self.tool_name : String
      "gated"
    end

    def execute
      "ran"
    end
  end

  # A state that reports a fixed input and records what it is given.
  class FixedInputState < CrystalLLM::Chat::ToolCallState
    getter recorded = [] of Hash(String, JSON::Any)?

    def input(tool_call : CrystalLLM::ToolCall) : Hash(String, JSON::Any)?
      {"requests" => JSON::Any.new([] of JSON::Any)}
    end

    def record_input(tool_call : CrystalLLM::ToolCall, input : Hash(String, JSON::Any)?) : Hash(String, JSON::Any)?
      @recorded << input
      input
    end
  end

  # A state whose calls all run in another process.
  class ElsewhereState < CrystalLLM::Chat::ToolCallState
    def running_elsewhere?(tool_call : CrystalLLM::ToolCall) : Bool
      true
    end
  end

  def self.chat : CrystalLLM::Chat
    ChatSpec.scripted_chat.with_tools(Echo)
  end

  def self.answer : CrystalLLM::Message
    CrystalLLM::Message.new(role: :assistant, content: "hello", model: "scripted-1", input_tokens: 1,
      output_tokens: 1)
  end

  def self.tool_call_message(name : String = "echo") : CrystalLLM::Message
    CrystalLLM::Message.new(role: :assistant, content: "",
      tool_calls: [CrystalLLM::ToolCall.new(id: "call_1", name: name, arguments: {"text" => JSON::Any.new("hello")})])
  end

  def self.multi_tool_call_message : CrystalLLM::Message
    CrystalLLM::Message.new(role: :assistant, content: "", tool_calls: [
      CrystalLLM::ToolCall.new(id: "call_1", name: "echo", arguments: {"text" => JSON::Any.new("first")}),
      CrystalLLM::ToolCall.new(id: "call_2", name: "echo", arguments: {"text" => JSON::Any.new("second")}),
    ])
  end

  def self.stop_call(*ids : String) : CrystalLLM::Message
    CrystalLLM::Message.new(role: :assistant, content: "",
      tool_calls: ids.map { |id| CrystalLLM::ToolCall.new(id: id, name: "stop") }.to_a)
  end

  def self.results(chat : CrystalLLM::Chat) : Array(String?)
    chat.messages.select(&.tool_result?).map(&.content)
  end
end

describe CrystalLLM::Chat do
  before_each { ChatLoopSpec.runs.clear }

  describe "a blank assistant message" do
    it "counts as a placeholder when a process died before the provider answered" do
      calls = ChatSpec.script(ChatLoopSpec.answer)
      chat = ChatLoopSpec.chat
      chat.add_message(role: :user, content: "Echo")
      chat.add_message(ChatLoopSpec.tool_call_message)
      chat.add_message(ChatSpec.tool_result("call_1", "hello"))
      chat.add_message(role: :assistant, content: "")

      chat.complete?.should be_false
      chat.complete.try(&.content).should eq("hello")
      calls.size.should eq(1)
    end

    it "counts as the answer once the provider finished it" do
      ChatSpec.script
      chat = ChatLoopSpec.chat
      chat.add_message(role: :user, content: "Echo")
      chat.add_message(ChatLoopSpec.tool_call_message)
      chat.add_message(ChatSpec.tool_result("call_1", "hello"))
      chat.add_message(CrystalLLM::Message.new(role: :assistant, content: "", finish_reason: :stop))

      chat.complete?.should be_true
    end

    it "stops the loop when the provider itself returns one" do
      calls = ChatSpec.script(CrystalLLM::Message.new(role: :assistant, content: ""))
      chat = ChatLoopSpec.chat
      chat.add_message(role: :user, content: "Echo")
      chat.add_message(ChatLoopSpec.tool_call_message)
      chat.add_message(ChatSpec.tool_result("call_1", "hello"))

      chat.complete

      calls.size.should eq(1)
    end
  end

  describe "#ask_later" do
    it "refuses attachments for an MCP prompt" do
      ChatSpec.script
      prompt = CrystalLLM::MCP::Prompt.new(CrystalLLM.mcp(url: "https://mcp.example.com/mcp"), {} of String => JSON::Any)

      expect_raises(ArgumentError, /no attachments/) { ChatLoopSpec.chat.ask_later(prompt, with: "notes.txt") }
    end

    it "treats an empty attachment list as none for an MCP prompt" do
      ChatSpec.script
      prompt = CrystalLLM::MCP::Prompt.new(CrystalLLM.mcp(url: "https://mcp.example.com/mcp"), {} of String => JSON::Any)

      ChatLoopSpec.chat.raise_if_prompt_attachments!(prompt, [] of String)
    end

    it "stages the question without asking the model" do
      calls = ChatSpec.script
      chat = ChatLoopSpec.chat

      chat.ask_later(%(Echo "hello" back to me.))

      calls.should be_empty
      chat.complete?.should be_false
      chat.messages.last.role.should eq("user")
    end
  end

  describe "#say" do
    it "answers through #ask" do
      calls = ChatSpec.script(ChatSpec.streamed("hello"))
      chat = ChatLoopSpec.chat
      chunks = [] of String?

      chat.say("Echo", with: File.join(__DIR__, "fixtures/ruby.png")) { |chunk| chunks << chunk.content }
        .content.should eq("hello")

      calls.first.messages.last.content.should eq("Echo")
      calls.first.messages.last.attachments.size.should eq(1)
      chunks.should eq(["hello"])
    end
  end

  describe "#complete?" do
    it "walks the agentic-loop state machine" do
      ChatSpec.script
      chat = ChatLoopSpec.chat
      chat.complete?.should be_true # nothing staged yet

      chat.ask_later(%(Echo "hello" back to me.))
      chat.complete?.should be_false # model owes a response

      chat.add_message ChatLoopSpec.tool_call_message
      chat.complete?.should be_false # tools owe results

      chat.run_tools
      chat.complete?.should be_false # model owes a response again

      chat.add_completion ChatLoopSpec.answer
      chat.complete?.should be_true # answered, no tools
    end

    it "is not complete while a tool round is partially answered" do
      ChatSpec.script
      chat = ChatLoopSpec.chat
      chat.ask_later("Echo twice.")
      chat.add_message ChatLoopSpec.multi_tool_call_message
      chat.add_message ChatSpec.tool_result("call_1", "first")

      chat.complete?.should be_false
    end

    it "is complete on a chat with only instructions" do
      ChatSpec.script
      ChatLoopSpec.chat.with_instructions("Be terse.").complete?.should be_true
    end

    it "ignores trailing instructions when deciding whether the model owes a response" do
      ChatSpec.script
      chat = ChatLoopSpec.chat
      chat.ask_later(%(Echo "hello" back to me.))
      chat.with_instructions("Be terse.", append: true)

      chat.complete?.should be_false
    end
  end

  describe "#cancel" do
    it "marks the chat for one-shot cancellation" do
      ChatSpec.script
      chat = ChatLoopSpec.chat
      chat.cancel.should be(chat)
      chat.cancelled?.should be_true
    end

    it "raises before the next model request and clears the cancellation flag" do
      calls = ChatSpec.script
      chat = ChatLoopSpec.chat
      chat.ask_later(%(Echo "hello" back to me.))
      chat.cancel

      expect_raises(CrystalLLM::CancelledError, "Chat generation cancelled") { chat.step }
      chat.cancelled?.should be_false
      calls.should be_empty
    end

    it "raises while streaming when the block cancels the chat" do
      ChatSpec.script(ChatSpec.streamed("one", "two"))
      chat = ChatLoopSpec.chat
      chat.ask_later("Count slowly.")
      chunks = [] of String?

      expect_raises(CrystalLLM::CancelledError, "Chat generation cancelled") do
        chat.complete do |chunk|
          chunks << chunk.content
          chat.cancel
        end
      end

      chunks.should eq(["one"])
      chat.cancelled?.should be_false
      chat.messages.map(&.role).should eq(%w[user assistant])
      chat.messages.last.cancelled?.should be_true
    end

    it "raises before appending a non-streaming response when cancelled during the request" do
      ChatSpec.script
      chat = ChatLoopSpec.chat
      ChatSpec.script(Proc(ChatSpec::Call, CrystalLLM::Message).new do |_call|
        chat.cancel
        ChatLoopSpec.answer
      end)
      chat.ask_later(%(Echo "hello" back to me.))

      expect_raises(CrystalLLM::CancelledError, "Chat generation cancelled") { chat.generate }
      chat.cancelled?.should be_false
      chat.messages.map(&.role).should eq(["user"])
      chat.cost.total.not_nil!.should be > 0
    end

    it "raises before executing pending tool calls and closes them as unfinished" do
      ChatSpec.script
      chat = ChatLoopSpec.chat
      chat.ask_later(%(Echo "hello" back to me.))
      chat.add_message ChatLoopSpec.tool_call_message
      chat.cancel

      expect_raises(CrystalLLM::CancelledError, "Chat generation cancelled") { chat.run_tools }
      chat.messages.last.tool_call_id.should eq("call_1")
      chat.messages.last.content.to_s.should contain("did not finish")
    end

    describe "when a tool cancels the chat" do
      it "keeps the result of a tool that returned, so it never runs twice" do
        ChatSpec.script(ChatLoopSpec.stop_call("call_1"), ChatLoopSpec.answer)
        chat = ChatLoopSpec.chat.with_tools(ChatLoopSpec::Stop)
        ChatLoopSpec.current = chat

        expect_raises(CrystalLLM::CancelledError) { chat.ask("Go") }
        chat.ask("Never mind")

        ChatLoopSpec.runs.should eq(["stop"])
        ChatLoopSpec.results(chat).should eq(["stopped"])
      end

      it "closes the calls that never started, so the next ask goes on" do
        ChatSpec.script(ChatLoopSpec.stop_call("call_1", "call_2"), ChatLoopSpec.answer)
        chat = ChatLoopSpec.chat.with_tools(ChatLoopSpec::Stop)
        ChatLoopSpec.current = chat

        expect_raises(CrystalLLM::CancelledError) { chat.ask("Go") }

        chat.waiting?.should be_false
        chat.ask("Never mind").content.should eq("hello")
        ChatLoopSpec.runs.should eq(["stop"])
        ChatLoopSpec.results(chat).first.should eq("stopped")
        ChatLoopSpec.results(chat).last.to_s.should contain("did not finish")
      end

      it "raises from run_tools when the last tool cancels the chat" do
        ChatSpec.script
        chat = ChatLoopSpec.chat.with_tools(ChatLoopSpec::Stop)
        ChatLoopSpec.current = chat
        chat.ask_later("Go")
        chat.add_message ChatLoopSpec.stop_call("call_1")

        expect_raises(CrystalLLM::CancelledError) { chat.run_tools }
        chat.cancelled?.should be_false
        ChatLoopSpec.results(chat).should eq(["stopped"])
      end

      it "keeps the results of tools running concurrently" do
        ChatSpec.script(ChatLoopSpec.stop_call("call_1", "call_2"), ChatLoopSpec.answer)
        chat = ChatLoopSpec.chat.with_tools(ChatLoopSpec::Stop).with_tool_options(concurrency: :fibers)
        ChatLoopSpec.current = chat

        begin
          chat.ask("Go")
        rescue CrystalLLM::CancelledError
        end
        chat.ask("Never mind")

        results = ChatLoopSpec.results(chat)
        ChatLoopSpec.runs.size.should eq(results.count("stopped"))
        results.size.should eq(2)
      end
    end

    it "closes a call another tool round left waiting for approval" do
      ChatSpec.script
      chat = ChatLoopSpec.chat.with_tools(ChatLoopSpec::Gated)
      chat.add_message(role: :user, content: "Go")
      chat.add_message(ChatLoopSpec.tool_call_message("gated"))
      chat.cancel

      expect_raises(CrystalLLM::CancelledError) { chat.step }

      chat.pending_questions.select(&.approval?).should be_empty
    end

    describe "with a pending call when the cancel arrives" do
      it "announces and records the closing message like any other" do
        ChatSpec.script
        chat = ChatLoopSpec.chat
        chat.add_message(role: :user, content: "Go")
        chat.add_message(ChatLoopSpec.tool_call_message)
        chat.cancel
        events = [] of String
        chat.before_message { events << "before" }
        chat.after_message { |message| events << message.role }

        expect_raises(CrystalLLM::CancelledError) { chat.step }

        events.should eq(%w[before tool])
      end

      it "clears the input the call was waiting on" do
        ChatSpec.script
        chat = ChatLoopSpec.chat
        chat.add_message(role: :user, content: "Go")
        chat.add_message(ChatLoopSpec.tool_call_message)
        chat.cancel
        state = ChatLoopSpec::FixedInputState.new
        chat.tool_call_state = state

        expect_raises(CrystalLLM::CancelledError) { chat.step }

        state.recorded.should eq([nil])
      end

      it "leaves a call another process is running" do
        ChatSpec.script
        chat = ChatLoopSpec.chat
        chat.add_message(role: :user, content: "Go")
        chat.add_message(ChatLoopSpec.tool_call_message)
        chat.cancel
        chat.tool_call_state = ChatLoopSpec::ElsewhereState.new

        expect_raises(CrystalLLM::CancelledError) { chat.step }

        chat.messages.last.tool_call?.should be_true
      end
    end

    it "drops a cancel that arrives after the last checkpoint" do
      ChatSpec.script(ChatLoopSpec.answer)
      chat = ChatLoopSpec.chat
      chat.after_message { chat.cancel }

      chat.ask("First").content.should eq("hello")
      chat.cancelled?.should be_false
    end

    it "reuses the chat after streaming cancellation, keeping the partial assistant message" do
      attempts = 0
      reply = Proc(ChatSpec::Call, CrystalLLM::Message).new do |call|
        attempts += 1
        call.on_chunk.try(&.call(CrystalLLM::Chunk.new(role: "assistant", content: "partial"))) if attempts == 1
        ChatLoopSpec.answer
      end
      ChatSpec.script(reply, reply)
      chat = ChatLoopSpec.chat

      expect_raises(CrystalLLM::CancelledError) { chat.ask("First") { chat.cancel } }
      chat.ask("Second").content.should eq("hello")
      chat.messages.map(&.role).should eq(%w[user assistant user assistant])
      chat.messages[1].content.should eq("partial")
      attempts.should eq(2)
      chat.cancelled?.should be_false
    end
  end

  describe "#generate" do
    it "calls the model once and appends the response" do
      answer = ChatLoopSpec.answer
      calls = ChatSpec.script(answer)
      chat = ChatLoopSpec.chat
      chat.ask_later(%(Echo "hello" back to me.))

      result = chat.generate

      result.should be(answer)
      chat.messages.last.should be(answer)
      calls.size.should eq(1)
    end
  end

  describe "#run_tools" do
    it "executes pending tool calls without asking the model, and returns self" do
      calls = ChatSpec.script
      chat = ChatLoopSpec.chat
      chat.ask_later(%(Echo "hello" back to me.))
      chat.add_message ChatLoopSpec.tool_call_message

      chat.run_tools.should be(chat)
      calls.should be_empty
      chat.messages.last.role.should eq("tool")
      chat.messages.last.content.should eq("hello")
    end

    it "does nothing when no tool calls are pending" do
      ChatSpec.script
      chat = ChatLoopSpec.chat
      chat.ask_later(%(Echo "hello" back to me.))

      size = chat.messages.size
      chat.run_tools
      chat.messages.size.should eq(size)
    end

    it "executes only the tool calls that have no results yet" do
      ChatSpec.script
      chat = ChatLoopSpec.chat
      chat.ask_later("Echo twice.")
      chat.add_message ChatLoopSpec.multi_tool_call_message
      chat.add_message ChatSpec.tool_result("call_1", "first")

      chat.run_tools

      results = chat.messages.select(&.tool_result?)
      results.map(&.tool_call_id).should eq(%w[call_1 call_2])
      results.last.content.should eq("second")
    end

    it "does nothing when every tool call in the round is answered" do
      ChatSpec.script
      chat = ChatLoopSpec.chat
      chat.ask_later("Echo twice.")
      chat.add_message ChatLoopSpec.multi_tool_call_message
      chat.add_message ChatSpec.tool_result("call_1", "first")
      chat.add_message ChatSpec.tool_result("call_2", "second")

      size = chat.messages.size
      chat.run_tools
      chat.messages.size.should eq(size)
    end

    it "passes the executing ToolCall to tools that declare tool_call:" do
      ChatSpec.script
      chat = ChatSpec.scripted_chat.with_tools(ChatLoopSpec::AttributedEcho)
      chat.ask_later(%(Echo "hello" back to me.))
      chat.add_message ChatLoopSpec.tool_call_message("attributed_echo")

      chat.run_tools

      chat.messages.last.content.should eq("hello via call_1")
    end
  end

  describe "#step" do
    it "generates when the model owes a response" do
      answer = ChatLoopSpec.answer
      ChatSpec.script(answer)
      chat = ChatLoopSpec.chat
      chat.ask_later(%(Echo "hello" back to me.))

      chat.step.should be(answer)
    end

    it "runs tools when the model asked for them" do
      calls = ChatSpec.script
      chat = ChatLoopSpec.chat
      chat.ask_later(%(Echo "hello" back to me.))
      chat.add_message ChatLoopSpec.tool_call_message

      chat.step

      calls.should be_empty
      chat.messages.last.role.should eq("tool")
    end

    it "returns nil once the conversation is complete" do
      ChatSpec.script
      chat = ChatLoopSpec.chat
      chat.ask_later(%(Echo "hello" back to me.))
      chat.add_completion ChatLoopSpec.answer

      chat.step.should be_nil
    end

    it "finishes an interrupted tool round before generating" do
      calls = ChatSpec.script
      chat = ChatLoopSpec.chat
      chat.ask_later("Echo twice.")
      chat.add_message ChatLoopSpec.multi_tool_call_message
      chat.add_message ChatSpec.tool_result("call_1", "first")

      chat.step

      calls.should be_empty
      chat.messages.count(&.tool_result?).should eq(2)
    end

    it "generates once every tool call in the round is answered" do
      answer = ChatLoopSpec.answer
      ChatSpec.script(answer)
      chat = ChatLoopSpec.chat
      chat.ask_later("Echo twice.")
      chat.add_message ChatLoopSpec.multi_tool_call_message
      chat.add_message ChatSpec.tool_result("call_1", "first")
      chat.add_message ChatSpec.tool_result("call_2", "second")

      chat.step.should be(answer)
    end
  end

  describe "#complete" do
    it "resumes a chat whose last message is an unanswered tool call" do
      calls = ChatSpec.script(ChatLoopSpec.answer)
      chat = ChatLoopSpec.chat
      chat.ask_later(%(Echo "hello" back to me.))
      chat.add_message ChatLoopSpec.tool_call_message

      response = chat.complete

      response.try(&.content).should eq("hello")
      chat.messages.map(&.role).should eq(%w[user assistant tool assistant])
      calls.size.should eq(1)
    end

    it "resumes a chat interrupted between tool executions" do
      answer = ChatLoopSpec.answer
      calls = ChatSpec.script(answer)
      chat = ChatLoopSpec.chat
      chat.ask_later("Echo twice.")
      chat.add_message ChatLoopSpec.multi_tool_call_message
      chat.add_message ChatSpec.tool_result("call_1", "first")

      chat.complete.should be(answer)
      chat.messages.map(&.role).should eq(%w[user assistant tool tool assistant])
      calls.size.should eq(1)
    end

    it "is a no-op on an already-complete chat" do
      answer = ChatLoopSpec.answer
      calls = ChatSpec.script
      chat = ChatLoopSpec.chat
      chat.ask_later(%(Echo "hello" back to me.))
      chat.add_completion answer

      chat.complete.should be(answer)
      calls.should be_empty
    end
  end

  describe "#add_completion" do
    it "appends the response and runs message callbacks" do
      ChatSpec.script
      received = [] of String?
      response = ChatLoopSpec.answer
      chat = ChatLoopSpec.chat
      chat.before_message { received << "before" }
      chat.after_message { |message| received << message.content }
      chat.ask_later(%(Echo "hello" back to me.))

      chat.add_completion response

      chat.messages.last.should be(response)
      received.should eq(["before", "hello"])
    end

    it "parses JSON content when the chat has a schema" do
      ChatSpec.script
      chat = ChatLoopSpec.chat
      chat.with_schema({type: "object", properties: {answer: {type: "string"}}})
      message = CrystalLLM::Message.new(role: :assistant, content: %({"answer":"hello"}))

      chat.add_completion message

      # Content stays the raw JSON string; parsing lives in Message#parsed
      message.content.should eq(%({"answer":"hello"}))
      message.parsed.should eq(JSON.parse(%({"answer":"hello"})))
    end
  end
end
