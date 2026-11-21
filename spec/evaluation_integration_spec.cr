# ported from spec/ruby_llm/evaluation_integration_spec.rb @ ruby_llm 2.2.3
#
# ruby_llm runs RSpec, Minitest, and its rake task in child Ruby processes.
# Here the spec integration (`crystal_llm/evaluation/spec`, which stands for
# ruby_llm's RSpec and Minitest modules) runs in this suite: `evaluates`
# defines one example per case below (the passing one, as the suite must
# pass), named "IntegrationSpecFormatting: correct", and `check`, the body
# of each example, is run directly on the failing case.
#
# Not ported: the three rake examples ("discovers conventional evaluations
# from rake...", "loads the application environment and selects an
# evaluation and case from rake", "rejects a misspelled evaluation"):
# ruby_llm's `ruby_llm:eval` task loads `app/evals/**/*_evaluation.rb` at
# run time, which a compiled Crystal program cannot do. An application runs
# its evaluations from its own code or its specs.
require "./spec_helper"
require "../src/crystal_llm/evaluation/spec"

class IntegrationSpecFormatting < CrystalLLM::Evaluation
  evaluator false

  def perform(input)
    input.as_s.upcase
  end

  def assertions
    assert_equal expected_output, output
  end
end

private def formatting_cases : Array(CrystalLLM::Evaluation::Case)
  [CrystalLLM::Evaluation::Case.new(name: "correct", inputs: "hello", expected_output: "HELLO"),
   CrystalLLM::Evaluation::Case.new(name: "regression", inputs: "goodbye", expected_output: "BONJOUR")]
end

describe IntegrationSpecFormatting do
  CrystalLLM::Evaluation::Spec.evaluates IntegrationSpecFormatting, dataset: formatting_cases, only: "correct"
end

describe CrystalLLM::Evaluation::Spec do
  it "fails a case's example with the actual failed assertion in its report" do
    error = expect_raises(Spec::AssertionFailed) do
      CrystalLLM::Evaluation::Spec.check(IntegrationSpecFormatting, formatting_cases.last)
    end

    message = error.message.to_s
    message.should contain("regression [1]: failed")
    message.should contain("BONJOUR")
    message.should contain("GOODBYE")
  end

  it "passes a case whose trials all pass" do
    report = CrystalLLM::Evaluation::Spec.check(IntegrationSpecFormatting, formatting_cases.first)

    report.passed?.should be_true
  end

  it "expects a report, trial, or result to pass, showing the report when it does not" do
    passed = IntegrationSpecFormatting.run(dataset: formatting_cases, only: "correct")
    failed = IntegrationSpecFormatting.run(dataset: formatting_cases, only: "regression")

    passed.should CrystalLLM::Evaluation::Spec.be_passed
    passed.first.should CrystalLLM::Evaluation::Spec.be_passed
    failed.should_not CrystalLLM::Evaluation::Spec.be_passed
    error = expect_raises(Spec::AssertionFailed) { failed.should CrystalLLM::Evaluation::Spec.be_passed }
    error.message.to_s.should contain("regression [1]: failed")
  end
end
