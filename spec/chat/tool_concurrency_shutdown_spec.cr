# ported from spec/ruby_llm/chat/tool_concurrency_shutdown_spec.rb @ ruby_llm 2.3.0.
# ruby_llm stops the Async task that runs the workers, or raises
# Async::Stop from a result callback. A Crystal fiber cannot be stopped from
# outside, so a callback that raises ends the run only once every worker has
# finished, with its cleanup run and its result reported, and the run raises
# what the callback raised first.
# Not ported: "closes worker resources when the host stops the parent async
# task" and "preserves cancellation before any worker is started" (they stop
# an Async task from outside, or make `Async::Queue.new` raise Async::Stop,
# which have no Crystal counterpart).

require "../spec_helper"

module ToolConcurrencyShutdownSpec
  class Stop < Exception
  end
end

describe CrystalLLM::Chat::ToolConcurrency do
  it "stops waiting workers when a result callback stops the async task" do
    release = Channel(Nil).new(1)
    closed = [] of String
    reported = [] of String
    workers = [] of Fiber
    calls = %w[first second].to_h { |name| {name, CrystalLLM::ToolCall.new(id: name, name: name)} }
    on_result = ->(call : CrystalLLM::ToolCall, _value : String) do
      reported << call.name
      release.send(nil) if call.name == "first"
      raise ToolConcurrencyShutdownSpec::Stop.new
    end

    expect_raises(ToolConcurrencyShutdownSpec::Stop) do
      CrystalLLM::Chat::ToolConcurrency.run(:fibers, calls, on_result: on_result) do |call|
        workers << Fiber.current
        begin
          release.receive if call.name == "second"
          call.name
        ensure
          closed << call.name
        end
      end
      reported << "returned"
    end

    workers.all?(&.dead?).should be_true
    closed.sort.should eq(%w[first second])
    reported.should eq(%w[first second])
  end
end
