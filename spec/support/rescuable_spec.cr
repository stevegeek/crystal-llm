# Crystal-only: Support::Rescuable, the compile-time `rescue_from` of Tool, Agent, and MCP.

require "../spec_helper"

module RescuableSpec
  class Fragile
    include CrystalLLM::Support::Rescuable

    getter label : String

    def initialize(@label : String = "fragile")
    end
  end

  class Named < Fragile
    rescue_from KeyError, with: :handle
    rescue_from IndexError, with: :handle_without_argument

    private def handle(error)
      "#{label}: #{error.message}"
    end

    private def handle_without_argument
      "handled"
    end
  end

  class Blocks < Fragile
    rescue_from(Exception) { "general" }
    rescue_from(ArgumentError) { |error| "#{label} got #{error.message}" }
    rescue_from("RescuableSpec::Missing", "DivisionByZeroError") { "named" }
    rescue_from(IO::Error, OverflowError) { |error| error.class.name }
  end

  class Parent < Fragile
    rescue_from(ArgumentError) { "from the parent" }
  end

  class Child < Parent
    rescue_from(KeyError) { "from the child" }
  end

  class Grandchild < Child
    rescue_from(ArgumentError) { "from the grandchild" }
  end

  # Declared after its subclasses were defined.
  class Parent
    rescue_from(IndexError) { "added later" }
  end

  class Reraising < Fragile
    class_property runs = 0

    rescue_from(ArgumentError) do |error|
      Reraising.runs += 1
      raise error
    end
  end

  class Plain < Fragile
  end
end

describe CrystalLLM::Support::Rescuable do
  describe ".rescue_from" do
    it "calls the named handler with the exception" do
      RescuableSpec::Named.new("tool").rescue_with_handler(KeyError.new("missing")).should eq("tool: missing")
    end

    it "calls a handler that takes no argument without one" do
      RescuableSpec::Named.new.rescue_with_handler(IndexError.new("out")).should eq("handled")
    end

    it "runs a block handler on the instance" do
      RescuableSpec::Blocks.new("worker").rescue_with_handler(ArgumentError.new("bad")).should eq("worker got bad")
    end

    it "prefers the handler declared last" do
      RescuableSpec::Blocks.new.rescue_with_handler(ArgumentError.new("bad")).should eq("fragile got bad")
      RescuableSpec::Blocks.new.rescue_with_handler(RuntimeError.new("other")).should eq("general")
    end

    it "takes several exception classes" do
      handled = RescuableSpec::Blocks.new
      handled.rescue_with_handler(IO::Error.new("closed")).should eq("IO::Error")
      handled.rescue_with_handler(OverflowError.new).should eq("OverflowError")
    end

    it "looks up exception classes named as Strings, and never matches a name that is no class" do
      RescuableSpec::Blocks.new.rescue_with_handler(DivisionByZeroError.new).should eq("named")
    end

    it "raises exceptions no handler matches" do
      expect_raises(RuntimeError, "unhandled") { RescuableSpec::Named.new.rescue_with_handler(RuntimeError.new("unhandled")) }
      expect_raises(RuntimeError, "unhandled") { RescuableSpec::Plain.new.rescue_with_handler(RuntimeError.new("unhandled")) }
    end

    it "raises what a handler re-raises, running the handler once" do
      RescuableSpec::Reraising.runs = 0

      expect_raises(ArgumentError, "again") { RescuableSpec::Reraising.new.rescue_with_handler(ArgumentError.new("again")) }
      RescuableSpec::Reraising.runs.should eq(1)
    end

    it "gives subclasses the handlers their parents declare, even after the subclass is defined" do
      RescuableSpec::Child.new.rescue_with_handler(ArgumentError.new("x")).should eq("from the parent")
      RescuableSpec::Child.new.rescue_with_handler(IndexError.new("x")).should eq("added later")
      RescuableSpec::Grandchild.new.rescue_with_handler(KeyError.new("x")).should eq("from the child")
    end

    it "prefers a subclass handler to its parent one" do
      RescuableSpec::Grandchild.new.rescue_with_handler(ArgumentError.new("x")).should eq("from the grandchild")
      RescuableSpec::Parent.new.rescue_with_handler(ArgumentError.new("x")).should eq("from the parent")
    end

    it "finds the handlers of the class an instance really is" do
      fragile = [RescuableSpec::Parent.new, RescuableSpec::Grandchild.new] of RescuableSpec::Fragile

      fragile.map(&.rescue_with_handler(ArgumentError.new("x")).to_s).should eq(["from the parent", "from the grandchild"])
    end
  end

  describe ".rescue_handler_for" do
    it "names the handler for an exception, or nothing" do
      RescuableSpec::Named.rescue_handler_for(KeyError.new("x")).should eq("handle")
      RescuableSpec::Named.rescue_handler_for(RuntimeError.new("x")).should be_nil
      RescuableSpec::Child.rescue_handler_for(ArgumentError.new("x")).should_not be_nil
    end

    it "stops at the class it is told to search within" do
      error = ArgumentError.new("x")

      RescuableSpec::Child.rescue_handler_for(error, within: RescuableSpec::Child).should be_nil
      RescuableSpec::Child.rescue_handler_for(error, within: RescuableSpec::Parent).should_not be_nil
      RescuableSpec::Grandchild.rescue_handler_for(KeyError.new("x"), within: RescuableSpec::Child).should_not be_nil
    end

    it "answers for the class an instance really is" do
      fragile = [RescuableSpec::Plain.new, RescuableSpec::Named.new] of RescuableSpec::Fragile

      fragile.map(&.class.rescue_handler_for(KeyError.new("x"))).should eq([nil, "handle"])
    end
  end

  describe ".rescue_handlers?" do
    it "tells whether the class or an ancestor declares a handler" do
      RescuableSpec::Plain.rescue_handlers?.should be_false
      RescuableSpec::Fragile.rescue_handlers?.should be_false
      RescuableSpec::Named.rescue_handlers?.should be_true
      RescuableSpec::Child.rescue_handlers?.should be_true
    end
  end
end
