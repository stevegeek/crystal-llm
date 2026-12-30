# ported from spec/ruby_llm/evaluation/result_spec.rb @ ruby_llm 2.3.0
require "../spec_helper"

describe CrystalLLM::Evaluation::Result do
  it "preserves boolean verdicts without turning a failure into an error" do
    CrystalLLM::Evaluation::Result.new(name: :correct, value: true).passed?.should be_true
    CrystalLLM::Evaluation::Result.new(name: :correct, value: false).status.should eq("failed")
    CrystalLLM::Evaluation::Result.new(name: :correct, value: nil).status.should eq("unassessed")
  end

  it "requires an explicit policy before counting probabilities as passes" do
    probability = CrystalLLM::Probability.new(probability: 0.8)
    measurement = CrystalLLM::Evaluation::Result.new(name: :correct, value: probability)

    measurement.status.should eq("measured")
    measurement.passed?.should be_false
    CrystalLLM::Evaluation::Result.new(name: :correct, value: probability, minimum: 0.8).passed?.should be_true
    CrystalLLM::Evaluation::Result.new(name: :correct, value: probability, minimum: 0.9).status.should eq("failed")
  end

  it "preserves score distributions and their native scale" do
    score = CrystalLLM::Score.new(score: 1.2, levels: %w[Bad Fair Good], probabilities: {0 => 0.1, 1 => 0.6, 2 => 0.3},
      confidence: 0.5)
    result = CrystalLLM::Evaluation::Result.new(name: :quality, value: score, minimum: 1)

    result.passed?.should be_true
    result.to_h["value"]["probabilities"].should eq(JSON.parse(%({"0": 0.1, "1": 0.6, "2": 0.3})))
    result.to_h["value"]["score"].should eq(1.2)
  end

  it "treats a refusal as unanswered without applying its minimum" do
    result = CrystalLLM::Evaluation::Result.new(name: :correct, value: CrystalLLM::Refusal.new, minimum: 0.8)

    result.value.should be_a(CrystalLLM::Refusal)
    result.status.should eq("unassessed")
    result.passed?.should be_false
  end

  it "does not reinterpret a choice confidence as quality" do
    choice = CrystalLLM::Choice.new(choice: :wrong, probabilities: {"wrong" => 1.0, "right" => 0.0}, confidence: 1.0)
    result = CrystalLLM::Evaluation::Result.new(name: :correct, value: choice)

    result.status.should eq("measured")
    expect_raises(ArgumentError, /Minimum/) do
      CrystalLLM::Evaluation::Result.new(name: :correct, value: choice, minimum: 0.8)
    end
  end

  it "serializes errors distinctly from verdicts and missing evidence" do
    result = CrystalLLM::Evaluation::Result.new(name: :correct, error: CrystalLLM::Error.new("Evaluator unavailable"))

    result.status.should eq("error")
    result.to_h["error"].should eq(JSON.parse(%({"class": "CrystalLLM::Error", "message": "Evaluator unavailable"})))
    result.passed?.should be_false
  end

  it "serializes a missing value as nil" do
    unassessed = CrystalLLM::Evaluation::Result.new(name: :correct, value: nil, reason: "No evidence")
    errored = CrystalLLM::Evaluation::Result.new(name: :correct, error: CrystalLLM::Error.new("Evaluator unavailable"))

    unassessed.to_h["value"].raw.should be_nil
    errored.to_h["value"].raw.should be_nil
    JSON.parse(unassessed.to_h.to_json)["value"].raw.should be_nil
  end
end
