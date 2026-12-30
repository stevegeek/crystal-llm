# ported from spec/ruby_llm/judgment_spec.rb @ ruby_llm 2.3.0

require "./spec_helper"
require "./support/fake_operations"
require "./support/judge_helpers"

private def probability
  CrystalLLM::Probability.new(probability: 0.9)
end

private def choice
  CrystalLLM::Choice.new(choice: "Billing & payments", probabilities: {"Billing & payments" => 1.0}, confidence: 1.0)
end

private def judgment(urgent = probability, department = choice)
  CrystalLLM::Judgment.new(answers: {:urgent => urgent, "department" => department}, model: "jev-latest",
    tokens: CrystalLLM::Tokens.new(input: 20, output: 10))
end

describe CrystalLLM::Judgment do
  it "looks up answers by either String or Symbol" do
    urgent = probability
    department = choice
    result = judgment(urgent, department)

    result[:urgent].should be(urgent)
    result["urgent"].should be(urgent)
    result.fetch(:department).should be(department)
    result[:missing].should be_nil
    expect_raises(KeyError) { result.fetch(:missing) }
    result.map { |name, answer| {name, answer.type} }.should eq([{"urgent", "probability"}, {"department", "choice"}])
    result.to_a.size.should eq(2)
  end

  it "serializes answers without discarding their uncertainty" do
    result = judgment

    result.to_h["model"].should eq("jev-latest")
    result.to_h["answers"].should eq(JSON.parse(%({
      "urgent": {"type": "probability", "probability": 0.9},
      "department": {"type": "choice", "choice": "Billing & payments",
                     "probabilities": {"Billing & payments": 1.0}, "confidence": 1.0}})))
    result.to_h["tokens"].should eq(JSON::Any.new(result.tokens.to_h))
    result.to_h["cost"].should eq(JSON::Any.new(result.cost.to_h))
    result.tokens.input.should eq(20)
    result.cost.total.should be_nil
  end

  it "exposes named answers as readers" do
    urgent = probability
    department = choice
    result = judgment(urgent, department)

    result.urgent.should be(urgent)
    result.department.should be(department)
    result.urgent.as(CrystalLLM::Probability).probability.should eq(0.9)
  end

  it "does not answer for a name without an answer" do
    expect_raises(KeyError) { judgment.missing }
  end

  it "does not invent confidence for a yes/no probability" do
    probability.responds_to?(:confidence).should be_false
    judgment(probability).inspect.should contain("CrystalLLM::Judgment")
    judgment(probability).inspect.should contain("answers")
  end

  it "keeps existing methods when a question name collides with them" do
    urgent = probability
    result = CrystalLLM::Judgment.new(answers: {"model" => urgent, "tokens" => urgent}, model: "jev-latest")

    result.model.should eq("jev-latest")
    result.tokens.should be_a(CrystalLLM::Tokens)
    result[:model].should be(urgent)
    result[:tokens].should be(urgent)
  end

  it "keeps the response and prices its tokens with the model it was given" do
    response = http_response(200, "{}")
    result = CrystalLLM::Judgment.new(answers: {"urgent" => probability}, model: "ops-1",
      tokens: CrystalLLM::Tokens.new(input: 1_000_000), raw: response, model_info: FakeOps.model("ops-1"))

    result.raw.as(CrystalLLM::Transport::Response).should be(response)
    result.cost.total.should eq(1.0)
    result.inspect.should eq(%(#<CrystalLLM::Judgment model: "ops-1", answers: ["urgent"]>))
  end

  describe ".judge" do
    questions = JudgeSpec.questions(%({"urgent": {"type": "probability", "instructions": "Is this urgent?"},
      "department": {"type": "choice", "options": {"Billing": null, "Support": null}},
      "frustration": {"type": "score", "levels": ["Calm", "Angry"]}}))

    it "judges text against typed questions" do
      reply = FakeLLM.json({model: "judge-1", answers: {
        urgent:      {type: "probability", probability: 0.8},
        department:  {type: "choice", choice: "Billing", probabilities: {Billing: 0.7, Support: 0.3}, confidence: 0.9},
        frustration: {type: "score", score: 0.4, levels: ["Calm", "Angry"], probabilities: {"0": 0.6, "1": 0.4},
                      confidence: 0.2},
      }, usage: {input: 20, output: 10}})
      FakeOps.with_server(reply) do |requests|
        result = CrystalLLM::Judgment.judge("Please help today", questions: questions, model: "judge-1",
          provider: :fakeops)

        result.model.should eq("judge-1")
        result["urgent"].as(CrystalLLM::Probability).probability.should eq(0.8)
        result["department"].as(CrystalLLM::Choice).choice.should eq("Billing")
        result["frustration"].as(CrystalLLM::Score).score.should eq(0.4)
        result.tokens.input.should eq(20)
        result.crystal_llm_usage_entries.map(&.operation).should eq(["judgment"])
        result.raw.should be_a(CrystalLLM::Transport::Response)
        {requests.first.method, requests.first.resource}.should eq({"POST", "/v1/judgments"})
        FakeOps.body(requests.first)["questions"].should eq(
          JSON.parse(%({"urgent": "Is this urgent?", "department": null, "frustration": null})))
      end
    end

    it "judges structured data and attachments" do
      reply = FakeLLM.json({model: "judge-1", answers: {urgent: {type: "probability", probability: 0.1},
                                                        department: {type: "probability", probability: 0.1},
                                                        frustration: {type: "probability", probability: 0.1}}})
      FakeOps.with_server(reply) do |requests|
        CrystalLLM::Judgment.judge(JSON.parse(%({"subject": "Refund"})), questions: questions, model: "judge-1",
          provider: :fakeops)
        CrystalLLM::Judgment.judge(nil, questions: questions, model: "judge-1", provider: :fakeops,
          with: IO::Memory.new("png"))

        FakeOps.body(requests[0])["input"].should eq(JSON.parse(%({"subject": "Refund"})))
        FakeOps.body(requests[1])["attachments"].as_a.size.should eq(1)
      end
    end

    it "rejects input that is neither text nor structured data" do
      FakeOps.configure

      expect_raises(ArgumentError, "Judgment input must be text, a Hash, or an Array") do
        CrystalLLM::Judgment.judge(nil, questions: questions, model: "judge-1", provider: :fakeops)
      end
      expect_raises(ArgumentError, "Judgment input must be text, a Hash, or an Array") do
        CrystalLLM::Judgment.judge(JSON::Any.new(7_i64), questions: questions, model: "judge-1", provider: :fakeops)
      end
    end
  end
end

describe CrystalLLM::Score do
  it "preserves fractional scores and copies structured level descriptions" do
    described = {"description" => JSON::Any.new("Calm")}
    levels = [JSON::Any.new(described), JSON.parse(%(["Angry"]))]
    score = CrystalLLM::Score.new(score: 0.4, levels: levels, probabilities: {0 => 0.6, 1 => 0.4}, confidence: 0.2)
    described["description"] = JSON::Any.new("Changed")

    score.to_h.should eq(json_hash(%({"type": "score", "score": 0.4, "levels": [{"description": "Calm"}, ["Angry"]],
      "probabilities": {"0": 0.6, "1": 0.4}, "confidence": 0.2})))
    score.type.should eq("score")
    score.probabilities.should eq({0 => 0.6, 1 => 0.4})
    score.levels.first["description"].should eq("Calm")
    score.inspect.should contain("score: 0.4")
  end

  it "takes levels given as plain values" do
    CrystalLLM::Score.new(score: 1, levels: ["Calm", {description: "Angry"}], probabilities: {0 => 0.5, 1 => 0.5},
      confidence: 1).levels.should eq([JSON::Any.new("Calm"), JSON.parse(%({"description": "Angry"}))])
  end

  it "rejects numbers JSON cannot carry" do
    expect_raises(ArgumentError, "Judgment data must contain finite numbers") do
      CrystalLLM::Score.new(score: 1, levels: [[Float64::NAN]], probabilities: {0 => 1.0}, confidence: 1)
    end
  end
end
