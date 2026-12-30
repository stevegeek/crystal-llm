# ported from the parts of spec/ruby_llm/support/instrumentation_spec.rb @ ruby_llm 2.3.0
# that do not need Chat, providers, or the operations.

require "../spec_helper"

private class ContextInstrumenter < CrystalLLM::Instrumenter
  getter entered = [] of String

  def initialize(@label : String)
  end

  def capture_context : CrystalLLM::Support::Instrumentation::Context?
    label = @label
    ->(block : Proc(Nil)) do
      @entered << "enter #{label}"
      block.call
      @entered << "leave #{label}"
      nil
    end
  end
end

private class OrderInstrumenter < CrystalLLM::Instrumenter
  def initialize(@label : String, @log : Array(String))
  end

  def instrument(name : String, payload : CrystalLLM::Support::Instrumentation::Payload,
                 &block : CrystalLLM::Support::Instrumentation::Payload -> T) : T forall T
    @log << "#{@label} before"
    result = block.call(payload)
    @log << "#{@label} after"
    result
  end
end

describe CrystalLLM::Support::Instrumentation do
  instrumentation = CrystalLLM::Support::Instrumentation

  it "emits structured events through an instrumenter" do
    instrumenter = CaptureInstrumenter.new
    config = CrystalLLM.config.dup
    config.instrumenter = instrumenter

    result = instrumentation.instrument("example.crystal_llm", provider: "openai", config: config) { :ok }

    result.should eq(:ok)
    instrumenter.events.size.should eq(1)
    instrumenter.events[0][0].should eq("example.crystal_llm")
    instrumenter.events[0][1]["provider"].should eq("openai")
  end

  it "uses the global configuration by default" do
    instrumenter = CaptureInstrumenter.new
    CrystalLLM.config.instrumenter = instrumenter

    CrystalLLM.instrument("example.crystal_llm", count: 2) { nil }

    instrumenter.events[0][1]["count"].should eq(2)
  end

  it "allows no-op events when no instrumenter is configured" do
    instrumentation.instrument("example.crystal_llm").should be_nil
  end

  it "runs the block when no instrumenter is configured" do
    instrumentation.instrument("example.crystal_llm") { :ok }.should eq(:ok)
  end

  it "emits an event that wraps nothing" do
    instrumenter = CaptureInstrumenter.new
    CrystalLLM.config.instrumenter = instrumenter

    instrumentation.instrument("example.crystal_llm", provider: "openai").should be_nil

    instrumenter.events.map(&.[0]).should eq(["example.crystal_llm"])
  end

  it "does not swallow errors from the instrumented block" do
    CrystalLLM.config.instrumenter = CrystalLLM::Instrumenter.new

    expect_raises(KeyError) do
      instrumentation.instrument("example.crystal_llm") { ({} of String => String)["missing"] }
    end
  end

  it "lets the block add to the payload" do
    instrumenter = CaptureInstrumenter.new
    CrystalLLM.config.instrumenter = instrumenter

    instrumentation.instrument("example.crystal_llm", provider: "openai") do |payload|
      payload["model_count"] = 3
    end

    instrumenter.events[0][1]["model_count"].should eq(3)
  end

  it "merges attributes over a payload without changing the one it was given" do
    instrumenter = CaptureInstrumenter.new
    CrystalLLM.config.instrumenter = instrumenter
    payload = CrystalLLM::Support::Instrumentation::Payload.new
    payload["provider"] = "openai"

    instrumentation.instrument("example.crystal_llm", payload, model: "gpt") { nil }

    payload.keys.should eq(["provider"])
    instrumenter.events[0][1].keys.should eq(["provider", "model"])
  end

  it "hands the callback of a ProcInstrumenter the payload after the work ran" do
    seen = [] of String
    CrystalLLM.config.instrumenter = CrystalLLM::ProcInstrumenter.new do |name, payload|
      seen << "#{name} #{payload["done"]?}"
    end

    CrystalLLM.instrument("example.crystal_llm") { |payload| payload["done"] = true }

    seen.should eq(["example.crystal_llm true"])
  end

  describe "subscribers" do
    it "passes every event through each subscriber, then the configured instrumenter" do
      log = [] of String
      first = OrderInstrumenter.new("first", log)
      second = OrderInstrumenter.new("second", log)
      CrystalLLM.config.instrumenter = OrderInstrumenter.new("configured", log)
      instrumentation.subscribe(first)
      instrumentation.subscribe(second)
      instrumentation.subscribe(first)
      begin
        instrumentation.instrument("example.crystal_llm") { log << "work"; :ok }.should eq(:ok)
      ensure
        instrumentation.unsubscribe(first)
        instrumentation.unsubscribe(second)
      end

      log.should eq([
        "first before", "second before", "configured before", "work",
        "configured after", "second after", "first after",
      ])

      log.clear
      instrumentation.instrument("example.crystal_llm") { nil }
      log.should eq(["configured before", "configured after"])
    end
  end

  describe "workflow context" do
    it "adds the current workflow to every event" do
      instrumenter = CaptureInstrumenter.new
      CrystalLLM.config.instrumenter = instrumenter
      workflow = CrystalLLM::Support::Instrumentation::Payload.new
      workflow["workflow_id"] = "article-42"

      instrumentation.with_workflow(workflow) do
        instrumentation.current_workflow.should eq(workflow)
        instrumentation.instrument("example.crystal_llm") { nil }
      end

      instrumentation.current_workflow.should be_nil
      instrumenter.events[0][1]["workflow_id"].should eq("article-42")
    end

    it "restores the outer workflow after an error" do
      outer = CrystalLLM::Support::Instrumentation::Payload.new
      outer["workflow_id"] = "outer"
      inner = CrystalLLM::Support::Instrumentation::Payload.new
      inner["workflow_id"] = "inner"

      instrumentation.with_workflow(outer) do
        expect_raises(Exception, "failure") do
          instrumentation.with_workflow(inner) { raise "failure" }
        end
        instrumentation.current_workflow.should eq(outer)
      end
    end
  end

  describe "an instrumenter with its own context" do
    it "captures each context once and re-enters them in order" do
      configured = ContextInstrumenter.new("configured")
      CrystalLLM.config.instrumenter = configured
      instrumentation.subscribe(configured)
      begin
        context = instrumentation.capture_context
        context.size.should eq(1)

        ran = false
        instrumentation.with_context(context) { ran = true }

        ran.should be_true
        configured.entered.should eq(["enter configured", "leave configured"])
      ensure
        instrumentation.unsubscribe(configured)
      end
    end

    it "captures nothing from instrumenters without a context" do
      CrystalLLM.config.instrumenter = CaptureInstrumenter.new
      instrumentation.capture_context.should be_empty
    end
  end
end
