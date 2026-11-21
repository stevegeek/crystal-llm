# Crystal-only: the Choice and Probability answers of a judgment.

require "./spec_helper"

describe CrystalLLM::Choice do
  it "holds the selected option and its distribution" do
    choice = CrystalLLM::Choice.new(choice: :refund, probabilities: {"refund" => 0.75, "escalate" => 0.25},
      confidence: 0.9)

    choice.choice.should eq("refund")
    choice.probabilities.should eq({"refund" => 0.75, "escalate" => 0.25})
    choice.confidence.should eq(0.9)
    choice.type.should eq("choice")
  end

  it "turns into a Hash and inspects as one line" do
    choice = CrystalLLM::Choice.new(choice: "refund", probabilities: {:refund => 1}, confidence: 1)

    choice.to_h.should eq(json_hash(
      %({"type": "choice", "choice": "refund", "probabilities": {"refund": 1.0}, "confidence": 1.0})
    ))
    choice.inspect.should eq(%(#<CrystalLLM::Choice choice: "refund", confidence: 1.0>))
  end
end

describe CrystalLLM::Probability do
  it "holds the probability of yes" do
    probability = CrystalLLM::Probability.new(probability: 0.25)

    probability.probability.should eq(0.25)
    probability.type.should eq("probability")
    probability.to_h.should eq(json_hash(%({"type": "probability", "probability": 0.25})))
    probability.inspect.should eq("#<CrystalLLM::Probability probability: 0.25>")
  end
end
