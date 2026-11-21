# ported from spec/ruby_llm/chat/tool_concurrency_lifecycle_spec.rb @ ruby_llm 2.2.3.
# Crystal runs tool calls on fibers only, so the example runs once,
# for "fibers", where ruby_llm runs it for threads and for fibers. ruby_llm's
# tool calls are plain values; here they are ToolCalls named after them.

require "../spec_helper"

module ToolConcurrencyLifecycleSpec
  class Account
    include CrystalLLM::Accounting::Usage::Owner

    getter name : String

    def initialize(@name : String)
    end
  end
end

describe CrystalLLM::Chat::ToolConcurrency do
  it "finishes repeated fibers workers without leaking caller context" do
    workers = [] of Fiber
    observed = [] of {CrystalLLM::Accounting::Usage::Owner?, Proc(CrystalLLM::Progress, Nil)?}
    caller = ToolConcurrencyLifecycleSpec::Account.new("caller")
    worker = ToolConcurrencyLifecycleSpec::Account.new("worker")
    listener = ->(_progress : CrystalLLM::Progress) { nil }
    calls = (1..10).to_h { |id| {id.to_s, CrystalLLM::ToolCall.new(id: id.to_s, name: id.to_s)} }

    CrystalLLM.with_owner(caller) do
      CrystalLLM::Support::ProgressReporter.listen(listener) do
        3.times do
          results = CrystalLLM::Chat::ToolConcurrency.run(:fibers, calls) do |call|
            workers << Fiber.current
            CrystalLLM.with_owner(worker) do
              CrystalLLM::Support::ProgressReporter.listen(nil) { "work" }
            end
            observed << {CrystalLLM::Accounting::Usage.owner, CrystalLLM::Support::ProgressReporter.listener}
            call.name
          end
          results.map { |result| result.try { |(call, value)| {call.name, value} } }
            .should eq(calls.keys.map { |name| {name, name} })
        end
        CrystalLLM::Accounting::Usage.owner.should be(caller)
        CrystalLLM::Support::ProgressReporter.listener.should eq(listener)
      end
    end

    workers.size.should eq(30)
    workers.all?(&.dead?).should be_true
    observed.size.should eq(30)
    observed.all? { |(owner, seen)| owner.same?(caller) && seen == listener }.should be_true
    CrystalLLM::Accounting::Usage.owner.should be_nil
    CrystalLLM::Support::ProgressReporter.listener.should be_nil
  end
end
