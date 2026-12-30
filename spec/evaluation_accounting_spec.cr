# ported from spec/ruby_llm/evaluation_accounting_spec.rb @ ruby_llm 2.3.0
#
# The task and the reviewer both use "fake-1" on one FakeLLM server (see
# `EvalSpec.with_reviewer_server`): a task chat reports 9 input and 2
# output tokens, a review 100 and 20, an embedding 3. The FakeLLM wire
# format reports input and output tokens only, so the example that sums the
# cache and thinking buckets scripts its replies. Embeddings come from
# FakeOps ("embed-1", 3 input tokens).
#
# "includes child threads and fibers without mixing concurrent evaluations
# or unrelated calls" runs the evaluations in fibers: Crystal fibers do not
# inherit fiber-local state, so the application's fiber carries it with
# `Support::FiberStorage`, as CrystalLLM's own fibers do.
#
# "preserves unknown totals when a failed evaluator attempt may have been
# billed" fails the evaluator's request with a connection the server drops,
# where ruby_llm raises ECONNRESET.
require "./spec_helper"
require "./support/evaluation_helpers"

# Embeddings come from FakeOps, whose wire format reports their tokens.
private EMBEDDING = FakeLLM.json({model: "embed-1", vectors: [[0.1, 0.2]], usage: {input: 3}})

private def accounting_cases : Array(CrystalLLM::Evaluation::Case)
  [CrystalLLM::Evaluation::Case.new(name: "greeting", inputs: "Hello")]
end

class AccountingSpecGreeting < CrystalLLM::Evaluation
  evaluator model: "fake-1", provider: :fake
  evaluation :correct, "The output greets the user"

  def perform(input)
    CrystalLLM.chat(model: "fake-1").ask(input.as_s).content
  end

  def assertions
    refute_empty output
  end
end

class AccountingSpecPlain < AccountingSpecGreeting
end

class AccountingSpecBuckets < CrystalLLM::Evaluation
  evaluator model: "scripted-1", provider: :scripted
  evaluation :correct, "The output greets the user"

  def perform(input)
    CrystalLLM.chat(model: "scripted-1").ask(input.as_s).content
  end
end

class AccountingSpecSetupCalls < AccountingSpecGreeting
  def setup
    CrystalLLM.embed("Setup", model: "embed-1", provider: :fakeops)
  end

  def teardown
    CrystalLLM.embed("Cleanup", model: "embed-1", provider: :fakeops)
  end
end

class AccountingSpecUngraded < CrystalLLM::Evaluation
  evaluator false

  def perform(input)
    CrystalLLM.chat(model: "fake-1").ask(input.as_s)
  end

  def assertions
    refute_empty output
  end
end

class AccountingSpecHistory < AccountingSpecGreeting
  class_property chat : CrystalLLM::Chat? = nil

  def perform(input)
    chat = self.class.chat.not_nil!
    chat.ask(input.as_s)
    chat
  end
end

class AccountingSpecConversation < AccountingSpecGreeting
  def perform(input)
    chat = CrystalLLM.chat(model: "fake-1")
    input.as_a.each { |question| chat.ask(question.as_s) }
    chat
  end
end

class AccountingSpecFailsAfterReply < AccountingSpecGreeting
  def perform(input)
    CrystalLLM.chat(model: "fake-1").ask(input.as_s)
    raise "Application failed"
  end
end

class AccountingSpecMalformed < AccountingSpecGreeting
end

class AccountingSpecUnreachable < AccountingSpecGreeting
end

class AccountingSpecGrouped < AccountingSpecGreeting
  evaluation :concise, "The output is brief"
end

class AccountingSpecPolicyLookup < CrystalLLM::Tool
  description "Look up the greeting policy."

  def execute
    CrystalLLM.embed("Policy", model: "embed-1", provider: :fakeops).vector.map(&.to_s).join(",")
  end
end

class AccountingSpecToolReviewer < CrystalLLM::Agent
  model "fake-1", provider: :fake
  tools AccountingSpecPolicyLookup
end

class AccountingSpecReviewerTools < AccountingSpecGreeting
  evaluator AccountingSpecToolReviewer
end

class AccountingSpecConcurrent < AccountingSpecGreeting
  class_getter ready = Channel(Nil).new(2)
  class_getter proceed = Channel(Nil).new(2)

  def perform(input)
    AccountingSpecConcurrent.ready.send(nil)
    AccountingSpecConcurrent.proceed.receive
    snapshot = CrystalLLM::Support::FiberStorage.snapshot
    done = Channel(Nil).new
    spawn do
      CrystalLLM::Support::FiberStorage.inherit(snapshot) { CrystalLLM.chat(model: "fake-1").ask(input.as_s) }
      done.send(nil)
    end
    done.receive
    CrystalLLM.chat(model: "fake-1").ask(input.as_s).content
  end
end

class AccountingSpecInner < AccountingSpecGreeting
end

class AccountingSpecOuter < AccountingSpecGreeting
  def perform(input)
    AccountingSpecInner.run(dataset: [CrystalLLM::Evaluation::Case.new(name: "greeting", inputs: "Hello")])
    "Hello"
  end
end

class AccountingSpecDetached < AccountingSpecGreeting
  class_getter proceed = Channel(Nil).new(1)
  class_getter finished = Channel(String?).new(1)

  def perform(input)
    snapshot = CrystalLLM::Support::FiberStorage.snapshot
    spawn do
      CrystalLLM::Support::FiberStorage.inherit(snapshot) do
        AccountingSpecDetached.proceed.receive
        AccountingSpecDetached.finished.send(CrystalLLM.chat(model: "fake-1").ask(input.as_s).content)
      end
    end
    "Hello"
  end
end

describe CrystalLLM::Evaluation do
  it "accounts for plain-text returns and every repetition" do
    EvalSpec.with_reviewer_server(verdict: "pass") do
      report = AccountingSpecPlain.run(dataset: accounting_cases, repetitions: 2)
      trial = report.first

      report.passed?.should be_true
      trial.result.should eq("Hello")
      report.tokens.should be_a(CrystalLLM::Tokens)
      report.cost.should be_a(CrystalLLM::Cost)
      report.tokens.to_h.should eq({"input_tokens" => 218, "output_tokens" => 44})
      trial.task_tokens.input.should eq(9)
      trial.evaluator_tokens.input.should eq(100)
      trial.cost.total.not_nil!.should be_close(trial.task_cost.total.not_nil! + trial.evaluator_cost.total.not_nil!, 1e-12)
      report.cost.total.not_nil!.should be_close(trial.cost.total.not_nil! * 2, 1e-12)
      report.to_s.lines.last.should end_with(", cost $%.4f" % report.cost.total.not_nil!)
      report.to_h["tokens"].should eq(JSON::Any.new(report.tokens.to_h))
      report.to_h["cost"].should eq(JSON::Any.new(report.cost.to_h))
      trial.to_h["task_tokens"].should eq(JSON::Any.new(trial.task_tokens.to_h))
      trial.to_h["evaluator_tokens"].should eq(JSON::Any.new(trial.evaluator_tokens.to_h))
    end
  end

  it "accounts for every repetition and the standard token buckets" do
    answer = CrystalLLM::Message.new(role: :assistant, content: "Hello", input_tokens: 9, output_tokens: 2,
      cache_read_tokens: 4, cache_write_tokens: 1)
    review = CrystalLLM::Message.new(role: :assistant,
      content: %({"correct": {"verdict": "pass", "reason": "It greets."}}), input_tokens: 90, output_tokens: 20,
      cache_read_tokens: 12, cache_write_tokens: 3, thinking_tokens: 3)
    ChatSpec.script(answer, review, answer, review)

    report = AccountingSpecBuckets.run(dataset: accounting_cases, repetitions: 2)

    report.passed?.should be_true
    report.tokens.to_h.should eq({"input_tokens" => 198, "output_tokens" => 44, "cache_read_tokens" => 32,
                                  "cache_write_tokens" => 8, "thinking_tokens" => 6})
    report.first.task_tokens.input.should eq(9)
    report.first.evaluator_tokens.input.should eq(90)
  end

  it "counts calls in setup and teardown even when their results are discarded" do
    EvalSpec.with_reviewer_server do
      FakeOps.with_server(EMBEDDING) do
        trial = AccountingSpecSetupCalls.run(dataset: accounting_cases).first

        trial.task_tokens.input.should eq(15)
        trial.tokens.input.should eq(115)
      end
    end
  end

  it "keeps task usage when model grading is disabled" do
    EvalSpec.with_reviewer_server do |requests|
      report = AccountingSpecUngraded.run(dataset: accounting_cases)

      report.passed?.should be_true
      report.first.evaluations.should be_empty
      report.first.evaluator_tokens.input.should be_nil
      report.tokens.to_h.should eq(report.first.task_tokens.to_h)
      report.cost.total.should eq(report.first.task_cost.total)
      report.tokens.input.should eq(9)
      EvalSpec.reviews(requests).should be_empty
    end
  end

  it "excludes a returned conversation history that was billed before the run" do
    EvalSpec.with_reviewer_server do
      chat = CrystalLLM.chat(model: "fake-1")
      chat.ask("Earlier question")
      AccountingSpecHistory.chat = chat

      trial = AccountingSpecHistory.run(dataset: accounting_cases).first

      chat.tokens.input.should eq(18)
      trial.task_tokens.input.should eq(9)
    end
  end

  it "sends every turn to the evaluator when perform returns a multi-turn chat" do
    EvalSpec.with_reviewer_server do |requests|
      dataset = [CrystalLLM::Evaluation::Case.new(name: "conversation", inputs: ["First question", "Follow-up"])]
      trial = AccountingSpecConversation.run(dataset: dataset).first
      evidence = EvalSpec.evidence(EvalSpec.reviews(requests).first)["actual"]

      trial.passed?.should be_true
      evidence["messages"].as_a.map(&.["content"]).should eq(["First question", "Hello", "Follow-up", "Hello"])
      trial.output.should eq("Hello")
      trial.task_tokens.input.should eq(18)
    end
  end

  it "keeps billed usage when application code fails after receiving a response" do
    EvalSpec.with_reviewer_server do
      trial = AccountingSpecFailsAfterReply.run(dataset: accounting_cases).first

      trial.status.should eq("error")
      trial.tokens.input.should eq(9)
      trial.cost.total.not_nil!.should be > 0
      trial.evaluator_tokens.to_h.should be_empty
    end
  end

  it "keeps the known evaluator cost when the returned assessment is malformed" do
    EvalSpec.with_reviewer_server(verdict: nil) do
      trial = AccountingSpecMalformed.run(dataset: accounting_cases).first

      trial.status.should eq("error")
      trial.evaluator_tokens.input.should eq(100)
      trial.evaluator_cost.total.not_nil!.should be > 0
      trial.cost.total.not_nil!.should be > 0
    end
  end

  it "preserves unknown totals when a failed evaluator attempt may have been billed" do
    EvalSpec.with_reviewer_server(status: 0) do
      trial = AccountingSpecUnreachable.run(dataset: accounting_cases).first

      trial.status.should eq("error")
      trial.task_cost.total.not_nil!.should be > 0
      trial.evaluator_cost.total.should be_nil
      trial.cost.total.should be_nil
      trial.tokens.input.should eq(9)
    end
  end

  it "counts a grouped evaluator request once for all its criteria" do
    EvalSpec.with_reviewer_server do
      trial = AccountingSpecGrouped.run(dataset: accounting_cases).first

      trial.evaluations.size.should eq(2)
      trial.evaluator_tokens.input.should eq(100)
    end
  end

  it "includes model calls made inside an evaluator tool" do
    EvalSpec.with_reviewer_server(tool_call: "accounting_spec_policy_lookup") do
      FakeOps.with_server(EMBEDDING) do
        trial = AccountingSpecReviewerTools.run(dataset: accounting_cases).first

        trial.passed?.should be_true
        trial.evaluator_tokens.input.should eq(115)
        trial.evaluator_tokens.output.should eq(24)
      end
    end
  end

  it "includes child fibers without mixing concurrent evaluations or unrelated calls" do
    EvalSpec.with_reviewer_server do
      reports = Channel(CrystalLLM::Evaluation::Report).new(2)
      2.times do
        spawn { reports.send(AccountingSpecConcurrent.run(dataset: accounting_cases)) }
      end
      2.times { AccountingSpecConcurrent.ready.receive }
      CrystalLLM.embed("Unrelated", model: "fake-1", provider: :fake)
      2.times { AccountingSpecConcurrent.proceed.send(nil) }
      finished = Array.new(2) { reports.receive }

      finished.all?(&.passed?).should be_true
      finished.map(&.first.task_tokens.input).should eq([18, 18])
      finished.map(&.tokens.input).should eq([118, 118])
    end
  end

  it "counts nested evaluations as task work and restores the outer scope" do
    EvalSpec.with_reviewer_server do
      trial = AccountingSpecOuter.run(dataset: accounting_cases).first

      trial.task_tokens.input.should eq(109)
      trial.evaluator_tokens.input.should eq(100)
      trial.tokens.input.should eq(209)
    end
  end

  it "keeps a finished report unchanged when detached work completes later" do
    EvalSpec.with_reviewer_server do
      report = AccountingSpecDetached.run(dataset: accounting_cases)
      AccountingSpecDetached.proceed.send(nil)

      AccountingSpecDetached.finished.receive.should eq("Hello")
      report.tokens.input.should eq(100)
      report.first.task_tokens.to_h.should be_empty
    end
  end
end
