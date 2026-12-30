# ported from spec/ruby_llm/chat/tool_concurrency_spec.rb @ ruby_llm 2.3.0

require "../spec_helper"

private def calls(*names : String) : Hash(String, CrystalLLM::ToolCall)
  names.to_h { |name| {name, CrystalLLM::ToolCall.new(id: name, name: name)} }
end

private def run(tool_calls, **options, &execute : CrystalLLM::ToolCall -> String)
  CrystalLLM::Chat::ToolConcurrency.run("fibers", tool_calls, **options, &execute)
end

private def names(results) : Array({String, String}?)
  results.map { |result| result.try { |(tool_call, value)| {tool_call.name, value} } }
end

# An instrumentation subscriber whose captured context fails to enter, or to
# leave.
private class FailingContext < CrystalLLM::Instrumenter
  def initialize(@failure : Exception, @after : Bool = false)
  end

  def capture_context : CrystalLLM::Support::Instrumentation::Context?
    CrystalLLM::Support::Instrumentation::Context.new do |block|
      raise @failure unless @after
      block.call
      raise @failure if @after
    end
  end
end

describe CrystalLLM::Chat::ToolConcurrency do
  tool_calls = calls("first", "second")

  it "runs tool calls on fibers, the one mode Crystal has" do
    CrystalLLM::Chat::ToolConcurrency::MODES.should eq(%w[fibers])
    names(CrystalLLM::Chat::ToolConcurrency.run(:fibers, tool_calls) { |tool_call| tool_call.name })
      .should eq([{"first", "first"}, {"second", "second"}])
  end

  it "refuses an unknown concurrency mode" do
    expect_raises(ArgumentError, "Unknown tool concurrency mode: threads. Available modes: fibers") do
      CrystalLLM::Chat::ToolConcurrency.run("threads", tool_calls) { |tool_call| tool_call.name }
    end
  end

  it "takes the tool calls of a message" do
    collection = CrystalLLM::ToolCall::Collection.new(tool_calls)

    names(run(collection) { |tool_call| tool_call.name.upcase }).should eq([{"first", "FIRST"}, {"second", "SECOND"}])
  end

  it "reports tool call results in the calling fiber" do
    reporters = [] of Fiber
    on_result = ->(_call : CrystalLLM::ToolCall, _value : String) { reporters << Fiber.current; nil }
    runners = [] of Fiber

    run(tool_calls, on_result: on_result) { |tool_call| runners << Fiber.current; tool_call.name }

    reporters.should eq([Fiber.current, Fiber.current])
    runners.should_not contain(Fiber.current)
    runners.uniq.size.should eq(2)
  end

  it "reports tool call results as they finish, and returns them in the order of the calls" do
    completed = [] of {String, String}
    on_result = ->(call : CrystalLLM::ToolCall, value : String) { completed << {call.name, value}; nil }

    results = run(calls("slow", "fast"), on_result: on_result) do |tool_call|
      sleep(tool_call.name == "slow" ? 50.milliseconds : 10.milliseconds)
      tool_call.name
    end

    completed.should eq([{"fast", "fast"}, {"slow", "slow"}])
    names(results).should eq([{"slow", "slow"}, {"fast", "fast"}])
  end

  it "propagates workflow context to tool calls" do
    workflow_context = CrystalLLM::Support::Instrumentation::Payload{"workflow_id" => "workflow-1", "workflow_step_id" => "step-1"}
    observed = [] of CrystalLLM::Support::Instrumentation::Payload?

    CrystalLLM::Support::Instrumentation.with_workflow(workflow_context) do
      run(tool_calls) do |tool_call|
        observed << CrystalLLM::Support::Instrumentation.current_workflow
        tool_call.name
      end
    end

    observed.should eq([workflow_context, workflow_context])
  end

  it "runs every call with the fiber storage of the caller" do
    cancelled = [] of String
    reports = [] of String
    owners = [] of CrystalLLM::Accounting::Usage::Owner?
    owner = ToolConcurrencySpec::Account.new
    listener = ->(progress : CrystalLLM::Progress) { reports << progress.message.to_s; nil }

    CrystalLLM::Support::Cancellation.watch(-> { cancelled << "checked"; nil }) do
      CrystalLLM::Support::ProgressReporter.listen(listener) do
        CrystalLLM::Accounting::Usage.with_owner(owner) do
          run(tool_calls) do |tool_call|
            CrystalLLM::Support::Cancellation.check
            CrystalLLM::Support::ProgressReporter.report(CrystalLLM::Progress.new(message: tool_call.name))
            owners << CrystalLLM::Accounting::Usage.owner
            tool_call.name
          end
        end
      end
    end

    cancelled.should eq(%w[checked checked])
    reports.sort.should eq(%w[first second])
    owners.should eq([owner, owner])
  end

  it "leaves the fiber storage of the caller as it was" do
    listener = ->(_progress : CrystalLLM::Progress) { nil }

    CrystalLLM::Support::ProgressReporter.listen(listener) do
      run(tool_calls) do |tool_call|
        CrystalLLM::Support::ProgressReporter.listen(nil) { tool_call.name }
      end
      CrystalLLM::Support::ProgressReporter.listener.should eq(listener)
    end
    CrystalLLM::Support::ProgressReporter.listener.should be_nil
  end

  it "lets a cancellation checkpoint stop a call" do
    expect_raises(CrystalLLM::CancelledError) do
      CrystalLLM::Support::Cancellation.watch(-> { raise CrystalLLM::CancelledError.new }) do
        run(tool_calls) do |tool_call|
          CrystalLLM::Support::Cancellation.check
          tool_call.name
        end
      end
    end
  end

  describe "with exclusive calls" do
    it "runs an exclusive call by itself, after the calls before it and before the calls after it" do
      events = [] of String
      exclusive = ->(tool_call : CrystalLLM::ToolCall) { tool_call.name == "click" }

      results = run(calls("read", "scroll", "click", "type", "look"), exclusive: exclusive) do |tool_call|
        events << "start #{tool_call.name}"
        sleep 5.milliseconds
        events << "finish #{tool_call.name}"
        tool_call.name
      end

      events.first(2).should eq(["start read", "start scroll"])
      events[2, 2].sort.should eq(["finish read", "finish scroll"])
      events[4, 4].should eq(["start click", "finish click", "start type", "start look"])
      events.last(2).sort.should eq(["finish look", "finish type"])
      names(results).map(&.try(&.[0])).should eq(%w[read scroll click type look])
    end

    it "does not start calls after an exclusive round that failed" do
      started = [] of String
      exclusive = ->(tool_call : CrystalLLM::ToolCall) { tool_call.name != "read" }

      expect_raises(ArgumentError, "click failed") do
        run(calls("read", "click", "type"), exclusive: exclusive) do |tool_call|
          started << tool_call.name
          raise ArgumentError.new("click failed") if tool_call.name == "click"
          tool_call.name
        end
      end
      started.should eq(%w[read click])
    end

    it "stops the rounds after one that paused, whose calls stay without a result" do
      exclusive = ->(_tool_call : CrystalLLM::ToolCall) { true }
      paused = ->(value : String) { value == "paused" }
      started = [] of String

      results = run(calls("read", "click", "type"), exclusive: exclusive, paused: paused) do |tool_call|
        started << tool_call.name
        tool_call.name == "click" ? "paused" : tool_call.name
      end

      started.should eq(%w[read click])
      names(results).should eq([{"read", "read"}, {"click", "paused"}, nil])
    end
  end

  describe "with workers" do
    many_calls = calls("1", "2", "3", "4", "5", "6")

    it "runs every call, no more than the workers at once" do
      running = 0
      peak = 0

      results = run(many_calls, workers: 2) do |tool_call|
        running += 1
        peak = {peak, running}.max
        sleep 10.milliseconds
        running -= 1
        "#{tool_call.name}0"
      end

      peak.should eq(2)
      names(results).should eq(many_calls.keys.map { |name| {name, "#{name}0"} })
    end

    it "starts no more calls once one has raised" do
      started = [] of String

      expect_raises(ArgumentError, "tool blew up") do
        run(many_calls, workers: 1) do |tool_call|
          started << tool_call.name
          raise ArgumentError.new("tool blew up")
        end
      end
      started.size.should eq(1)
    end

    it "starts no more fibers than the calls" do
      fibers = [] of Fiber

      run(tool_calls, workers: 8) { |tool_call| fibers << Fiber.current; sleep 1.millisecond; tool_call.name }

      fibers.uniq.size.should eq(2)
    end
  end

  it "raises the first error a tool call produced" do
    expect_raises(ArgumentError, "second failed") do
      run(tool_calls) do |tool_call|
        sleep 10.milliseconds if tool_call.name == "first"
        raise ArgumentError.new("#{tool_call.name} failed")
      end
    end
  end

  it "does not report the calls that raised" do
    reported = [] of String
    on_result = ->(call : CrystalLLM::ToolCall, _value : String) { reported << call.name; nil }

    expect_raises(ArgumentError, "second failed") do
      run(tool_calls, on_result: on_result) do |tool_call|
        raise ArgumentError.new("second failed") if tool_call.name == "second"
        tool_call.name
      end
    end
    reported.should eq(%w[first])
  end

  it "finishes every worker before propagating tool errors" do
    finished = [] of String
    failure = ArgumentError.new("tool failed")

    error = expect_raises(ArgumentError) do
      run(tool_calls) do |tool_call|
        sleep 5.milliseconds
        finished << tool_call.name
        raise failure
      end
    end
    error.should be(failure)
    finished.sort.should eq(%w[first second])
  end

  it "reports every result before raising the first callback failure" do
    reported = [] of {String, String}
    on_result = ->(call : CrystalLLM::ToolCall, value : String) do
      reported << {call.name, value}
      raise "callback #{reported.size} failed"
    end

    expect_raises(Exception, "callback 1 failed") { run(tool_calls, on_result: on_result) { "ok" } }
    reported.sort.should eq([{"first", "ok"}, {"second", "ok"}])
  end

  it "waits for remaining workers when a result callback fails" do
    finished = [] of String
    callback = ->(call : CrystalLLM::ToolCall, _value : String) do
      raise "callback failed" if call.name == "first"
      nil
    end

    expect_raises(Exception, "callback failed") do
      run(tool_calls, on_result: callback) do |tool_call|
        sleep 20.milliseconds if tool_call.name == "second"
        finished << tool_call.name
        tool_call.name
      end
    end
    finished.should eq(%w[first second])
  end

  it "returns an empty result without callbacks" do
    reported = [] of String
    on_result = ->(call : CrystalLLM::ToolCall, _value : String) { reported << call.name; nil }

    result = run({} of String => CrystalLLM::ToolCall, on_result: on_result) { raise "no tools" }

    result.should be_empty
    reported.should be_empty
  end

  describe "with an instrumentation context" do
    it "preserves tool values whatever the context returns" do
      subscriber = ToolConcurrencySpec::Tracing.new
      CrystalLLM::Support::Instrumentation.subscribe(subscriber)

      names(run(tool_calls) { |tool_call| tool_call.name }).should eq([{"first", "first"}, {"second", "second"}])
      subscriber.entered.should eq(2)
    ensure
      CrystalLLM::Support::Instrumentation.unsubscribe(subscriber) if subscriber
    end

    it "takes the context of the configured instrumenter" do
      config = CrystalLLM.config.dup
      tracing = ToolConcurrencySpec::Tracing.new
      config.instrumenter = tracing

      run(tool_calls, config: config) { |tool_call| tool_call.name }

      tracing.entered.should eq(2)
    end

    it "propagates context setup failures" do
      failure = RuntimeError.new("context setup failed")
      subscriber = FailingContext.new(failure)
      executed = [] of String
      CrystalLLM::Support::Instrumentation.subscribe(subscriber)

      error = expect_raises(RuntimeError) { run(tool_calls) { |tool_call| executed << tool_call.name; "ok" } }

      error.should be(failure)
      executed.should be_empty
    ensure
      CrystalLLM::Support::Instrumentation.unsubscribe(subscriber) if subscriber
    end

    it "does not publish successes when context teardown fails" do
      failure = RuntimeError.new("context teardown failed")
      subscriber = FailingContext.new(failure, after: true)
      reported = [] of String
      on_result = ->(call : CrystalLLM::ToolCall, _value : String) { reported << call.name; nil }
      CrystalLLM::Support::Instrumentation.subscribe(subscriber)

      error = expect_raises(RuntimeError) { run(tool_calls, on_result: on_result) { "ok" } }

      error.should be(failure)
      reported.should be_empty
    ensure
      CrystalLLM::Support::Instrumentation.unsubscribe(subscriber) if subscriber
    end
  end
end

module ToolConcurrencySpec
  class Account
    include CrystalLLM::Accounting::Usage::Owner
  end

  # An instrumenter that counts the fibers its context was entered in.
  class Tracing < CrystalLLM::Instrumenter
    getter entered = 0

    def capture_context : CrystalLLM::Support::Instrumentation::Context?
      CrystalLLM::Support::Instrumentation::Context.new do |block|
        @entered += 1
        block.call
      end
    end
  end
end
