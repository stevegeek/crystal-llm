# ported from spec/ruby_llm/evaluation_defaults_spec.rb @ ruby_llm 2.3.0
#
# The default chat model is "fake-1" on the FakeLLM server, which grades
# every criterion a reviewer's schema requires as passed; decision models
# are "judge-1" on FakeOps. Each example uses its own evaluation class.
#
# Not ported: the `expect(evaluation).not_to have_received(:new)` checks,
# which spy on the class; the requests made show that no case ran.
require "./spec_helper"
require "./support/evaluation_helpers"

private def default_cases : Array(CrystalLLM::Evaluation::Case)
  [CrystalLLM::Evaluation::Case.new(name: "greeting", inputs: "Hello", expected_output: "HELLO")]
end

class DefaultsSpecEcho < CrystalLLM::Evaluation
  def perform(input)
    input.as_s
  end
end

class DefaultsSpecPerformOnly < DefaultsSpecEcho
end

class DefaultsSpecWithAssertions < DefaultsSpecEcho
  def assertions
    assert_equal "Goodbye", output
  end
end

class DefaultsSpecGrounded < DefaultsSpecEcho
  evaluation :grounded, "Every claim has a citation"
end

class DefaultsSpecCustomCorrectness < DefaultsSpecEcho
  evaluation :correctness, "The response contains the order number"
end

class DefaultsSpecCorrectnessAndConcise < DefaultsSpecEcho
  evaluation :correctness
  evaluation :concise, "The answer contains no unnecessary detail"
end

class DefaultsSpecReferences < DefaultsSpecEcho
end

class DefaultsSpecExplicitCorrectness < DefaultsSpecEcho
  evaluation :correctness
end

class DefaultsSpecValues < DefaultsSpecEcho
  def perform(input)
    input
  end
end

class DefaultsSpecDisabled < DefaultsSpecEcho
  evaluator false

  def assertions
    refute_empty output
  end
end

class DefaultsSpecDisabledNoAssertions < DefaultsSpecEcho
  evaluator false
end

class DefaultsSpecDisabledParent < DefaultsSpecEcho
  evaluator false
end

class DefaultsSpecDisabledChild < DefaultsSpecDisabledParent
end

class DefaultsSpecEnabledGrandchild < DefaultsSpecDisabledChild
  evaluator model: "fake-1", provider: :fake
end

class DefaultsSpecResolvedParent < DefaultsSpecEcho
end

class DefaultsSpecResolvedChild < DefaultsSpecResolvedParent
  evaluation :concise, "The answer is brief"
end

class DefaultsSpecFactsParent < DefaultsSpecEcho
  evaluation :correctness, "The answer preserves every reference fact"
end

class DefaultsSpecFactsChild < DefaultsSpecFactsParent
  evaluation :correctness
end

class DefaultsSpecContradictory < DefaultsSpecEcho
end

class DefaultsSpecDisabledWithCriteria < DefaultsSpecEcho
  evaluator false
  evaluation :correctness
end

class DefaultsSpecPolicyJudge < CrystalLLM::Judge
  model EvalSpec::JUDGE_MODEL, provider: :fakeops
  probability :correctness, "The answer follows the policy in its citations"
  probability :grounded, "The answer cites its sources"
end

class DefaultsSpecJudged < DefaultsSpecEcho
  evaluator DefaultsSpecPolicyJudge
  evaluation :correctness, minimum: 0.8
end

class DefaultsSpecDecisionModel < DefaultsSpecEcho
  evaluator model: EvalSpec::JUDGE_MODEL, provider: :fakeops
end

class DefaultsSpecDecisionThreshold < DefaultsSpecDecisionModel
  evaluation :correctness, minimum: 0.8
end

class DefaultsSpecRefusedJudge < CrystalLLM::Judge
  model EvalSpec::JUDGE_MODEL, provider: :fakeops
  probability :correctness, "The answer agrees with the expected output"
  probability :concise, "The answer is brief"
end

class DefaultsSpecRefused < DefaultsSpecEcho
  evaluator DefaultsSpecRefusedJudge
  evaluation :correctness, minimum: 0.8
  evaluation :concise, minimum: 0.8
end

describe CrystalLLM::Evaluation do
  it "grades a perform-only evaluation against the reference using the configured default model" do
    EvalSpec.with_reviewer_server do |requests|
      report = DefaultsSpecPerformOnly.run(dataset: default_cases)

      report.passed?.should be_true
      report.first.assertion_count.should eq(0)
      EvalSpec.criteria(requests).should eq([["correctness"]])
      report.definitions.as_a.size.should eq(1)
      report.definitions[0]["name"].should eq("correctness")
      report.definitions[0]["instructions"].should eq("The answer agrees with the expected output")
      evidence = EvalSpec.evidence(requests.first)
      evidence["inputs"].should eq("Hello")
      evidence["actual"].should eq("Hello")
      evidence["expected_output"].should eq("HELLO")
      report.tokens.input.should eq(100)
      report.cost.total.should eq(report.first.evaluator_cost.total)
    end
  end

  it "keeps default correctness when assertions are added" do
    EvalSpec.with_reviewer_server do |requests|
      report = DefaultsSpecWithAssertions.run(dataset: default_cases)

      report.first.status.should eq("failed")
      report.first.assertion_failure.should be_a(CrystalLLM::Evaluation::Assertions::Failure)
      report.first.evaluations.first.passed?.should be_true
      EvalSpec.criteria(requests).should eq([["correctness"]])
    end
  end

  it "uses explicitly declared criteria as the complete set without requiring references" do
    EvalSpec.with_reviewer_server do |requests|
      report = DefaultsSpecGrounded.run(dataset: [CrystalLLM::Evaluation::Case.new(name: "citation", inputs: "See [1]")])

      report.passed?.should be_true
      EvalSpec.criteria(requests).should eq([["grounded"]])
      report.definitions.as_a.map(&.["instructions"]).should eq(["Every claim has a citation"])
    end
  end

  it "allows custom correctness instructions without adding the built-in definition" do
    EvalSpec.with_reviewer_server do |requests|
      report = DefaultsSpecCustomCorrectness.run(dataset: [CrystalLLM::Evaluation::Case.new(name: "order", inputs: "Order 42")])

      report.passed?.should be_true
      EvalSpec.criteria(requests).should eq([["correctness"]])
      report.definitions.as_a.map(&.["instructions"]).should eq(["The response contains the order number"])
    end
  end

  it "includes built-in correctness explicitly alongside another criterion in one request" do
    EvalSpec.with_reviewer_server do |requests|
      report = DefaultsSpecCorrectnessAndConcise.run(dataset: default_cases)

      report.passed?.should be_true
      EvalSpec.criteria(requests).should eq([%w[correctness concise]])
      report.first.evaluations.map(&.name).should eq(%w[correctness concise])
      report.tokens.input.should eq(100)
    end
  end

  it "validates all selected references before starting any case" do
    EvalSpec.with_reviewer_server do |requests|
      cases = default_cases << CrystalLLM::Evaluation::Case.new(name: "missing", inputs: "No reference")

      expect_raises(ArgumentError, /expected_output.*missing/) { DefaultsSpecReferences.run(dataset: cases) }
      requests.should be_empty
      DefaultsSpecReferences.run(dataset: cases, only: "greeting").passed?.should be_true
    end
  end

  it "requires references for explicitly requested built-in correctness too" do
    EvalSpec.with_reviewer_server do |requests|
      dataset = [CrystalLLM::Evaluation::Case.new(name: "missing", inputs: "Hello")]

      expect_raises(ArgumentError, /expected_output.*missing/) { DefaultsSpecExplicitCorrectness.run(dataset: dataset) }
      requests.should be_empty
    end
  end

  it "accepts false, zero, and explicit null as reference values" do
    EvalSpec.with_reviewer_server do |requests|
      dataset = [false, 0, nil].map do |value|
        CrystalLLM::Evaluation::Case.new(name: value.inspect, inputs: value, expected_output: value)
      end
      report = DefaultsSpecValues.run(dataset: dataset)

      report.passed?.should be_true
      requests.map { |request| EvalSpec.evidence(request)["expected_output"] }.should eq([false, 0, nil])
    end
  end

  it "disables model grading explicitly while keeping assertions and reports" do
    EvalSpec.with_reviewer_server do |requests|
      report = DefaultsSpecDisabled.run(dataset: [CrystalLLM::Evaluation::Case.new(name: "no_reference", inputs: "Hello")])

      DefaultsSpecDisabled.evaluator.should be_false
      report.passed?.should be_true
      report.definitions.as_a.should be_empty
      report.first.evaluations.should be_empty
      report.first.assertion_count.should be > 0
      report.cost.total.should be_nil
      requests.should be_empty
    end
  end

  it "does not pass an evaluation with grading disabled and no assertions" do
    EvalSpec.with_reviewer_server do |requests|
      DefaultsSpecDisabledNoAssertions.run(dataset: default_cases).first.status.should eq("measured")
      requests.should be_empty
    end
  end

  it "inherits disabled grading and lets a child reenable it without changing its parent" do
    EvalSpec.with_reviewer_server do
      DefaultsSpecDisabledChild.evaluator.should be_false
      DefaultsSpecEnabledGrandchild.run(dataset: default_cases).passed?.should be_true
      DefaultsSpecDisabledParent.evaluator.should be_false
    end
  end

  it "does not turn resolved defaults into inherited explicit criteria" do
    EvalSpec.with_reviewer_server do |requests|
      DefaultsSpecResolvedParent.run(dataset: default_cases)
      DefaultsSpecResolvedChild.run(dataset: default_cases)
      DefaultsSpecResolvedParent.run(dataset: default_cases)

      EvalSpec.criteria(requests).should eq([["correctness"], ["concise"], ["correctness"]])
      DefaultsSpecResolvedParent.definitions.should be_empty
    end
  end

  it "allows inherited correctness instructions to be replaced without modifying the parent" do
    EvalSpec.with_reviewer_server do
      DefaultsSpecFactsChild.run(dataset: default_cases).definitions[0]["instructions"]
        .should eq("The answer agrees with the expected output")
      DefaultsSpecFactsParent.run(dataset: default_cases).definitions[0]["instructions"]
        .should eq("The answer preserves every reference fact")
    end
  end

  it "rejects contradictory disabled grading configurations" do
    EvalSpec.with_reviewer_server do |requests|
      expect_raises(ArgumentError, /disabled evaluator/) { DefaultsSpecContradictory.evaluator(false, model: "fake-1") }
      expect_raises(ArgumentError, /semantic evaluations with evaluator false/) do
        DefaultsSpecDisabledWithCriteria.run(dataset: default_cases)
      end
      requests.should be_empty
    end
  end

  describe "with a decision model" do
    it "uses a configured Judge own questions including correctness without imposing reference requirements" do
      EvalSpec.with_judge_server(EvalSpec.judgment(correctness: 0.9, grounded: 0.9)) do |requests|
        report = DefaultsSpecJudged.run(dataset: [CrystalLLM::Evaluation::Case.new(name: "policy", inputs: "See [1]")])

        report.first.evaluations.map(&.name).should eq(%w[correctness grounded])
        report.first.evaluations.first.passed?.should be_true
        FakeOps.body(requests.first)["questions"]["correctness"].should eq("The answer follows the policy in its citations")
      end
    end

    it "retains native correctness probabilities and requires an explicit threshold to count them as passes" do
      EvalSpec.with_judge_server(EvalSpec.judgment(correctness: 0.9)) do |requests|
        measured = DefaultsSpecDecisionModel.run(dataset: default_cases)
        accepted = DefaultsSpecDecisionThreshold.run(dataset: default_cases)

        measured.first.status.should eq("measured")
        measured.first.evaluations.first.value.should be_a(CrystalLLM::Probability)
        accepted.passed?.should be_true
        FakeOps.body(requests.last)["questions"]["correctness"].should eq("The answer agrees with the expected output")
      end
    end

    it "keeps successful evaluations when a thresholded question is refused" do
      reply = FakeLLM.json({model:   EvalSpec::JUDGE_MODEL,
                            answers: {correctness: {type: "refusal"}, concise: {type: "probability", probability: 0.95}},
                            usage:   {input: 80, output: 1}})
      EvalSpec.with_judge_server(reply) do
        results = DefaultsSpecRefused.run(dataset: default_cases).first.evaluations

        results.map(&.name).should eq(%w[correctness concise])
        results.first.value.should be_a(CrystalLLM::Refusal)
        results.first.status.should eq("unassessed")
        results.first.error.should be_nil
        results.last.value.should be_a(CrystalLLM::Probability)
        results.last.passed?.should be_true
      end
    end
  end
end
