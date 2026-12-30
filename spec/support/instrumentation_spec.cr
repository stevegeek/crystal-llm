# ported from spec/ruby_llm/support/instrumentation_spec.rb @ ruby_llm 2.3.0. The
# events of the one-shot operations are in accounting/operation_spec.cr.

require "../spec_helper"
require "../support/chat_helpers"
require "../support/openai_provider"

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

private class InstrumentationProbe < CrystalLLM::Tool
  description "Probes"

  def self.tool_name : String
    "instrumentation_probe"
  end

  def execute(value : String)
    "tool #{value}"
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

  describe "chat events" do
    it "describes the whole completion flow" do
      reply = CrystalLLM::Message.new(role: :assistant, content: "done", model: "scripted-1", input_tokens: 10,
        output_tokens: 5, cache_read_tokens: 2, thinking_tokens: 1)
      ChatSpec.script(reply)
      CrystalLLM.config.instrumenter = instrumenter = CaptureInstrumenter.new

      response = ChatSpec.scripted_chat.with_temperature(0.2).ask("Hello")

      name, payload = instrumenter.events.last
      name.should eq("chat.crystal_llm")
      payload["provider"].should eq("scripted")
      payload["model"].should eq("scripted-1")
      payload["response"].as(CrystalLLM::Message).content.should eq("done")
      payload["response_model"].should eq("scripted-1")
      payload["tokens"].as(CrystalLLM::Tokens).to_h.should eq(response.tokens.to_h)
      payload["cost"].as(CrystalLLM::Cost).total.should eq(response.cost.total)
      payload["temperature"].should eq(0.2)
      payload["streaming"].should eq(false)
      payload.has_key?("operation").should be_false
      payload.has_key?("result").should be_false
      payload["input_messages"].as(Array(CrystalLLM::Message)).first.content.should eq("Hello")
      payload["messages_after"].as(Array(CrystalLLM::Message)).last.content.should eq("done")
    end

    it "marks streaming chats when a block is passed" do
      ChatSpec.script(ChatSpec.streamed("done"))
      CrystalLLM.config.instrumenter = instrumenter = CaptureInstrumenter.new

      ChatSpec.scripted_chat.ask("Hello") { |_chunk| }

      instrumenter.events.last[1]["streaming"].should eq(true)
    end

    it "emits one usage event for every transport attempt" do
      done = FakeLLM.json({model: "gpt-4o", choices: [{message: {role: "assistant", content: "done"},
                                                       finish_reason: "stop"}],
                           usage: {prompt_tokens: 5, completion_tokens: 2}})
      CrystalLLM::Provider.register(:openai, CrystalLLM::Providers::OpenAI)
      failed = FakeLLM.json({error: {message: "try again"}}, status: 500)
      OpenAISpec.with_server(failed, done) do |provider, _requests|
        instrumenter = CaptureInstrumenter.new
        context = CrystalLLM.context do |config|
          config.openai_api_key = "test"
          config.openai_api_base = provider.config.openai_api_base
          config.max_retries = 1
          config.retry_interval = 0.0
          config.instrumenter = instrumenter
        end

        context.chat(model: "gpt-4o", provider: :openai, protocol: :chat_completions).ask("Hello")

        events = instrumenter.events.select { |(name, _)| name == "usage.crystal_llm" }.map(&.[1])
        events.map(&.["status"]).should eq(%w[failed succeeded])
        events.last["operation"].should eq("chat")
        events.last["provider"].should eq("openai")
        events.last["model"].should eq("gpt-4o")
        tokens = events.last["tokens"].as(CrystalLLM::Tokens)
        {tokens.input, tokens.output}.should eq({5, 2})
        events.last["cost"].as(CrystalLLM::Cost).total.should_not be_nil
      end
    end
  end

  it "describes a tool call with its arguments and result" do
    call = CrystalLLM::ToolCall.new(id: "call_1", name: "instrumentation_probe",
      arguments: {"value" => JSON::Any.new("ok")})
    ChatSpec.script(CrystalLLM::Message.new(role: :assistant, content: nil, tool_calls: [call]),
      CrystalLLM::Message.new(role: :assistant, content: "complete"))
    CrystalLLM.config.instrumenter = instrumenter = CaptureInstrumenter.new

    chat = ChatSpec.scripted_chat.with_tools(InstrumentationProbe)
    chat.ask("Use the tool")

    payload = instrumenter.events.find! { |(name, _)| name == "tool_call.crystal_llm" }[1]
    payload["provider"].should eq("scripted")
    payload["model"].should eq("scripted-1")
    payload["tool_name"].should eq("instrumentation_probe")
    payload["tool_call_id"].should eq(chat.messages.find!(&.tool_call?).tool_calls.first.id)
    payload["tool_arguments"].should eq({"value" => JSON::Any.new("ok")})
    payload["result"].should eq("tool ok")
    payload["result_content"].should eq("tool ok")
    payload["result_class"].should eq("String")
    payload["tool"].should be_a(InstrumentationProbe)
    payload.has_key?("operation").should be_false
  end
end
