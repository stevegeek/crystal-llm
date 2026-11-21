require "./spec_helper"
require "./support/chat_helpers"

# ported from spec/ruby_llm/tool_rescue_from_spec.rb @ ruby_llm 2.2.3: the
# examples that run the tool through a chat (spec/tool_rescue_from_spec.cr
# has those that need none, and the Tool-level forms of these). ruby_llm
# stubs `provider.complete`; these examples script the provider instead.
# Handlers are declared when a class is defined, so each example has its
# own tool class. Not ported: "validates its arguments as Agent.rescue_from
# does" and "leaves a call you make yourself to you" (no chat; the first is
# a compile error here), "handles an exception from resume" and "resumes
# with the model arguments as keywords" (Task is not ported yet), the
# `:threads` form of "sends the handler result to the model" (Crystal runs
# tool calls concurrently only as fibers: "threads" raises ArgumentError),
# and the "MCP tools" and "code execution" groups (MCP and CodeExecution
# are not ported yet).
module ChatToolRescueFromSpec
  class Failing < CrystalLLM::Tool
    def self.tool_name : String
      "lookup"
    end

    def execute
      raise RuntimeError.new("the service broke")
    end
  end

  class NamedHandler < Failing
    rescue_from RuntimeError, with: :handle

    private def handle(error)
      {error: "Failed: #{error.message}"}
    end
  end

  class ZeroArityHandler < Failing
    rescue_from RuntimeError, with: :handle

    private def handle
      "handled"
    end
  end

  class BlockHandler < Failing
    rescue_from(RuntimeError) { |error| "#{name}: #{error.message}" }
  end

  class LastWins < Failing
    rescue_from(Exception) { "general" }
    rescue_from(RuntimeError) { "specific" }
  end

  class RateLimited < Failing
    rescue_from("CrystalLLM::MissingSpecError", "CrystalLLM::RateLimitError") { "named" }

    def execute
      raise CrystalLLM::RateLimitError.new("slow down")
    end
  end

  class Unmatched < Failing
    rescue_from(ArgumentError) { "unused" }
  end

  class Reraising < Failing
    class_property runs = 0

    rescue_from(RuntimeError) do |error|
      Reraising.runs += 1
      raise error
    end
  end

  class HaltingHandler < Failing
    rescue_from(RuntimeError) { halt "stopped" }
  end

  class Booking < CrystalLLM::Tool
    rescue_from(Exception) { "swallowed" }

    def self.tool_name : String
      "booking"
    end

    def execute
      ask("Window or aisle?")
    end
  end

  class AskingHandler < CrystalLLM::Tool
    rescue_from(RuntimeError) { "Retry: #{ask("Try another date?", choices: %w[yes no])}" }

    def self.tool_name : String
      "booking"
    end

    def execute
      raise RuntimeError.new("sold out")
    end
  end

  class AskingTwice < CrystalLLM::Tool
    rescue_from(RuntimeError) { "#{ask("Seat?")} then #{ask("Meal?")}" }

    def self.tool_name : String
      "booking"
    end

    def execute
      raise RuntimeError.new("no #{ask("Date?")}")
    end
  end

  class Cancelled < Failing
    rescue_from(Exception) { "swallowed" }

    def execute
      raise CrystalLLM::CancelledError.new
    end
  end

  class Parent < Failing
  end

  class Child < Parent
  end

  class Parent
    rescue_from(RuntimeError) { "added later" }
  end

  class OverridingParent < Failing
  end

  class OverridingChild < OverridingParent
    rescue_from(RuntimeError) { "from the child" }
  end

  class OverridingParent
    rescue_from(RuntimeError) { "from the parent" }
  end

  class OverridesCall < CrystalLLM::Tool
    rescue_from(RuntimeError) { |error| "Recovered: #{error.message}" }

    def self.tool_name : String
      "lookup"
    end

    def call(arguments : Hash(String, JSON::Any), *, tool_call : CrystalLLM::ToolCall? = nil) : CrystalLLM::ToolResult
      raise RuntimeError.new("call broke")
    end
  end

  class Flaky < Failing
    rescue_from(RuntimeError) { |error| {error: error.message} }
  end

  class Steady < CrystalLLM::Tool
    def self.tool_name : String
      "steady"
    end

    def execute
      "fine"
    end
  end

  class Recovering < Failing
    rescue_from(RuntimeError) { "recovered" }
  end

  def self.calls(*names : String) : CrystalLLM::Message
    tool_calls = names.to_a.map_with_index do |name, index|
      CrystalLLM::ToolCall.new(id: "call_#{index}", name: name, arguments: {} of String => JSON::Any)
    end
    CrystalLLM::Message.new(role: :assistant, content: "", tool_calls: tool_calls)
  end

  def self.answer : CrystalLLM::Message
    CrystalLLM::Message.new(role: :assistant, content: "done", input_tokens: 1, output_tokens: 1)
  end

  def self.results(chat : CrystalLLM::Chat) : Array(String?)
    chat.messages.select(&.tool_result?).map(&.content)
  end

  def self.chat_with(tool : T.class, name : String = "lookup") : CrystalLLM::Chat forall T
    ChatSpec.script(calls(name), answer)
    ChatSpec.scripted_chat.with_tools(tool)
  end

  def self.result_of(tool : T.class, name : String = "lookup") : String? forall T
    chat = chat_with(tool, name)
    chat.ask("Go")
    results = results(chat)
    results.size.should eq(1)
    results.first
  end
end

describe CrystalLLM::Tool do
  describe ".rescue_from" do
    it "returns the named handler result as the call result" do
      ChatToolRescueFromSpec.result_of(ChatToolRescueFromSpec::NamedHandler)
        .should eq(%({"error":"Failed: the service broke"}))
    end

    it "calls a zero-arity handler without arguments" do
      ChatToolRescueFromSpec.result_of(ChatToolRescueFromSpec::ZeroArityHandler).should eq("handled")
    end

    it "runs a block handler on the tool instance" do
      ChatToolRescueFromSpec.result_of(ChatToolRescueFromSpec::BlockHandler).should eq("lookup: the service broke")
    end

    it "prefers the handler declared last" do
      ChatToolRescueFromSpec.result_of(ChatToolRescueFromSpec::LastWins).should eq("specific")
    end

    it "looks up exception classes named as Strings when an exception is raised" do
      ChatToolRescueFromSpec.result_of(ChatToolRescueFromSpec::RateLimited).should eq("named")
    end

    it "raises exceptions no handler matches" do
      expect_raises(RuntimeError, "the service broke") do
        ChatToolRescueFromSpec.result_of(ChatToolRescueFromSpec::Unmatched)
      end
    end

    it "raises what a handler re-raises, running the handler once" do
      ChatToolRescueFromSpec::Reraising.runs = 0

      expect_raises(RuntimeError, "the service broke") do
        ChatToolRescueFromSpec.result_of(ChatToolRescueFromSpec::Reraising)
      end
      ChatToolRescueFromSpec::Reraising.runs.should eq(1)
    end

    it "lets a handler end the turn with halt" do
      calls = ChatSpec.script(ChatToolRescueFromSpec.calls("lookup"), ChatToolRescueFromSpec.answer)
      chat = ChatSpec.scripted_chat.with_tools(ChatToolRescueFromSpec::HaltingHandler)

      chat.ask("Go")

      chat.messages.last.content.should eq("stopped")
      chat.messages.last.finish_reason.should eq("halted")
      calls.size.should eq(1)
    end

    it "leaves questions from ask to the chat" do
      chat = ChatToolRescueFromSpec.chat_with(ChatToolRescueFromSpec::Booking, "booking")

      chat.ask("Go")

      chat.pending_questions.map(&.message).should eq(["Window or aisle?"])
    end

    it "lets a handler ask, and reads its answer when the call runs again" do
      chat = ChatToolRescueFromSpec.chat_with(ChatToolRescueFromSpec::AskingHandler, "booking")

      chat.ask("Go")
      chat.answer(chat.pending_questions.first.id, "yes").complete

      ChatToolRescueFromSpec.results(chat).should eq(["Retry: yes"])
    end

    it "counts a handler question after the questions execute asked" do
      chat = ChatToolRescueFromSpec.chat_with(ChatToolRescueFromSpec::AskingTwice, "booking")

      chat.ask("Go")
      %w[Monday aisle pasta].each do |reply|
        chat.pending_questions.size.should eq(1)
        chat.answer(chat.pending_questions.first.id, reply).complete
      end

      ChatToolRescueFromSpec.results(chat).should eq(["aisle then pasta"])
    end

    it "leaves cancellations alone" do
      expect_raises(CrystalLLM::CancelledError) do
        ChatToolRescueFromSpec.result_of(ChatToolRescueFromSpec::Cancelled)
      end
    end

    it "gives subclasses the handlers their parents declare, even after the subclass is defined" do
      ChatToolRescueFromSpec.result_of(ChatToolRescueFromSpec::Child).should eq("added later")
    end

    it "prefers a subclass handler to its parent one" do
      ChatToolRescueFromSpec.result_of(ChatToolRescueFromSpec::OverridingChild).should eq("from the child")
    end

    it "covers a tool that overrides call" do
      ChatToolRescueFromSpec.result_of(ChatToolRescueFromSpec::OverridesCall).should eq("Recovered: call broke")
    end
  end

  describe "in a chat" do
    it "raises a tool exception without a handler, as before" do
      chat = ChatToolRescueFromSpec.chat_with(ChatToolRescueFromSpec::Failing)

      expect_raises(RuntimeError, "the service broke") { chat.ask("Go") }
    end

    [nil, "fibers"].each do |mode|
      it "sends the handler result to the model with #{mode || "sequential"} tool calls" do
        ChatSpec.script(ChatToolRescueFromSpec.calls("lookup", "steady"), ChatToolRescueFromSpec.answer)
        chat = ChatSpec.scripted_chat
          .with_tools(ChatToolRescueFromSpec::Flaky, ChatToolRescueFromSpec::Steady)
          .with_tool_options(concurrency: mode)

        response = chat.ask("Go")

        response.content.should eq("done")
        ChatToolRescueFromSpec.results(chat).sort_by(&.to_s).should eq([%({"error":"the service broke"}), "fine"].sort)
      end
    end

    it "reports the handler result to after_tool_result" do
      seen = [] of CrystalLLM::Tool::Content
      chat = ChatToolRescueFromSpec.chat_with(ChatToolRescueFromSpec::Recovering)
        .after_tool_result { |result| seen << result }

      chat.ask("Go")

      seen.should eq(["recovered"])
    end
  end
end
