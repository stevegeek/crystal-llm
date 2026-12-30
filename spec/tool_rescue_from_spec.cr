# ported from spec/ruby_llm/tool_rescue_from_spec.rb @ ruby_llm 2.3.0: the
# examples that need no chat, and the Tool-level forms of those that run the
# tool through one. ruby_llm specifies Tool.rescue_from through a chat, the
# one place the handlers run; spec/chat_tool_rescue_from_spec.cr has those
# examples as upstream runs them. Here `ToolRunner` runs the tool the way a
# chat does, so each check sits next to the tool without a provider in
# between. "tells whether a tool class has handlers" and
# "#rescue_with_handler" cover Crystal-only API.

require "./spec_helper"
require "./support/tool_helpers"

module ToolRescueSpec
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

    def execute
      ask("Window or aisle?")
    end
  end

  class AskingHandler < CrystalLLM::Tool
    rescue_from(RuntimeError) { "Retry: #{ask("Try another date?", choices: %w[yes no])}" }

    def execute
      raise RuntimeError.new("sold out")
    end
  end

  class AskingTwice < CrystalLLM::Tool
    rescue_from(RuntimeError) { "#{ask("Seat?")} then #{ask("Meal?")}" }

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

    def call(arguments : Hash(String, JSON::Any), *, tool_call : CrystalLLM::ToolCall? = nil) : CrystalLLM::ToolResult
      raise RuntimeError.new("call broke")
    end
  end
end

private def result_of(tool : CrystalLLM::Tool) : String?
  ToolRunner.run(tool).content
end

describe CrystalLLM::Tool do
  describe ".rescue_from" do
    it "returns the named handler result as the call result" do
      result_of(ToolRescueSpec::NamedHandler.new).should eq(%({"error":"Failed: the service broke"}))
    end

    it "calls a zero-arity handler without arguments" do
      result_of(ToolRescueSpec::ZeroArityHandler.new).should eq("handled")
    end

    it "runs a block handler on the tool instance" do
      result_of(ToolRescueSpec::BlockHandler.new).should eq("lookup: the service broke")
    end

    it "prefers the handler declared last" do
      result_of(ToolRescueSpec::LastWins.new).should eq("specific")
    end

    it "looks up exception classes named as Strings" do
      result_of(ToolRescueSpec::RateLimited.new).should eq("named")
    end

    it "raises exceptions no handler matches" do
      expect_raises(RuntimeError, "the service broke") { result_of(ToolRescueSpec::Unmatched.new) }
      expect_raises(RuntimeError, "the service broke") { result_of(ToolRescueSpec::Failing.new) }
    end

    it "raises what a handler re-raises, running the handler once" do
      ToolRescueSpec::Reraising.runs = 0

      expect_raises(RuntimeError, "the service broke") { result_of(ToolRescueSpec::Reraising.new) }
      ToolRescueSpec::Reraising.runs.should eq(1)
    end

    it "lets a handler end the turn with halt" do
      runner = ToolRunner.run(ToolRescueSpec::HaltingHandler.new)

      runner.result.should eq(CrystalLLM::Tool::Halt.new("stopped"))
    end

    it "leaves questions from ask to the chat" do
      runner = ToolRunner.run(ToolRescueSpec::Booking.new)

      runner.pending_questions.map(&.message).should eq(["Window or aisle?"])
    end

    it "lets a handler ask, and reads its answer when the call runs again" do
      runner = ToolRunner.run(ToolRescueSpec::AskingHandler.new)

      runner.answer("yes")

      runner.content.should eq("Retry: yes")
    end

    it "counts a handler question after the questions execute asked" do
      runner = ToolRunner.run(ToolRescueSpec::AskingTwice.new)

      %w[Monday aisle pasta].each { |reply| runner.answer(reply) }

      runner.content.should eq("aisle then pasta")
    end

    it "leaves cancellations alone" do
      expect_raises(CrystalLLM::CancelledError) { result_of(ToolRescueSpec::Cancelled.new) }
    end

    it "gives subclasses the handlers their parents declare, even after the subclass is defined" do
      result_of(ToolRescueSpec::Child.new).should eq("added later")
    end

    it "prefers a subclass handler to its parent one" do
      result_of(ToolRescueSpec::OverridingChild.new).should eq("from the child")
      ToolRescueSpec::OverridingChild.rescue_handler_for(RuntimeError.new, within: ToolRescueSpec::OverridingChild)
        .should_not be_nil
    end

    it "covers a tool that overrides call" do
      result_of(ToolRescueSpec::OverridesCall.new).should eq("Recovered: call broke")
    end

    it "leaves a call you make yourself to you" do
      expect_raises(RuntimeError, "the service broke") { ToolRescueSpec::LastWins.new.call }
    end

    it "tells whether a tool class has handlers" do
      ToolRescueSpec::Failing.rescue_handlers?.should be_false
      ToolRescueSpec::Child.rescue_handlers?.should be_true
      CrystalLLM::Tool.rescue_handlers?.should be_false
    end
  end

  describe "#rescue_with_handler" do
    it "returns the handler's value as a tool result, whatever tool it is called on" do
      tools = [ToolRescueSpec::NamedHandler.new, ToolRescueSpec::LastWins.new] of CrystalLLM::Tool

      tools.map(&.rescue_with_handler(RuntimeError.new("down"))).should eq(
        [JSON.parse(%({"error": "Failed: down"})), "specific"])
    end
  end
end
