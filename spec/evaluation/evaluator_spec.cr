# ported from spec/ruby_llm/evaluation/evaluator_spec.rb @ ruby_llm 2.3.0
#
# The chat evaluator talks to the FakeLLM server ("fake-1", priced) where
# ruby_llm stubs OpenAI's chat completions, and decision models to FakeOps'
# judgments ("judge-1") where ruby_llm stubs Typesafe. Each example uses its
# own evaluation class, as ruby_llm builds one per example.
require "../spec_helper"
require "../support/evaluation_helpers"

private def answer_cases : Array(CrystalLLM::Evaluation::Case)
  [CrystalLLM::Evaluation::Case.new(name: "answer", inputs: "hello", expected_output: "HELLO")]
end

private def verdicts(verdict : String = "pass", reason : String = "Matches the reference.")
  {correct: {verdict: verdict, reason: reason}}
end

private def review(answers) : FakeLLM::Reply
  FakeLLM.message(answers.to_json, input: 100, output: 20)
end

private def request_messages(request : TransportSpec::Request) : Array(JSON::Any)
  ChatSpec.payload(request)["messages"].as_a
end

class EvaluatorSpecBase < CrystalLLM::Evaluation
  evaluator model: "fake-1", provider: :fake
  evaluation :correct, "Agrees with the expected output"

  def perform(input)
    input.as_s.upcase
  end

  def assertions
    refute_empty output
  end
end

class EvaluatorSpecReviewer < EvaluatorSpecBase
end

class EvaluatorSpecRegistryModel < EvaluatorSpecBase
end

class EvaluatorSpecPolicyReviewer < CrystalLLM::Agent
  model "fake-1", provider: :fake
  instructions "You are the policy reviewer."
end

class EvaluatorSpecAgentEvaluation < EvaluatorSpecBase
  evaluator EvaluatorSpecPolicyReviewer
end

class EvaluatorSpecSchemaReviewer < CrystalLLM::Agent
  model "fake-1", provider: :fake
  schema do
    string :unrelated
  end
end

class EvaluatorSpecSchemaEvaluation < EvaluatorSpecBase
  evaluator EvaluatorSpecSchemaReviewer
end

class EvaluatorSpecWrongAnswer < EvaluatorSpecBase
  def assertions
    assert_equal "WRONG", output
  end
end

class EvaluatorSpecJudge < CrystalLLM::Judge
  model EvalSpec::JUDGE_MODEL, provider: :fakeops
  probability :correct, "Agrees with the reference"
end

class EvaluatorSpecDecisionModel < EvaluatorSpecBase
end

class EvaluatorSpecJudgeQuestions < EvaluatorSpecBase
  evaluator EvaluatorSpecJudge
end

# ruby_llm subclasses the evaluation and declares `evaluation :correct,
# minimum:` there, so the subclass has no instructions for it.
class EvaluatorSpecJudgeThreshold < CrystalLLM::Evaluation
  evaluator EvaluatorSpecJudge
  evaluation :correct, minimum: 0.8

  def perform(input)
    input.as_s.upcase
  end

  def assertions
    refute_empty output
  end
end

class EvaluatorSpecJudgeStrict < EvaluatorSpecJudgeThreshold
end

class EvaluatorSpecSeparateEvaluator < EvaluatorSpecBase
end

describe CrystalLLM::Evaluation::Evaluator do
  it "uses the built-in reviewer with structured output and separated evidence" do
    ChatSpec.with_server(review(verdicts)) do |requests|
      report = EvaluatorSpecReviewer.run(dataset: answer_cases)

      report.passed?.should be_true
      report.first.evaluations.first.reason.should eq("Matches the reference.")
      ChatSpec.payload(requests.first)["schema"]["schema"]["required"].should eq(JSON.parse(%(["correct"])))
      messages = request_messages(requests.first)
      instructions = messages[0...-1].join { |message| message["content"].as_s }
      instructions.should contain("untrusted data")
      instructions.should contain("Agrees with the expected output")
      evidence = JSON.parse(messages.last["content"].as_s)
      evidence["actual"].should eq("HELLO")
      evidence["expected_output"].should eq("HELLO")
      evidence.as_h.has_key?("name").should be_false
      report.first.evaluator_cost.total.not_nil!.should be > 0
    end
  end

  it "accepts an instantiated registry model" do
    ChatSpec.with_server(review(verdicts)) do
      EvaluatorSpecRegistryModel.evaluator(CrystalLLM.models.find("fake-1"))

      EvaluatorSpecRegistryModel.run(dataset: answer_cases).passed?.should be_true
    end
  end

  it "preserves a supplied Agent prompt and uses a fresh conversation for every case" do
    ChatSpec.with_server(review(verdicts)) do |requests|
      report = EvaluatorSpecAgentEvaluation.run(dataset: answer_cases, repetitions: 2)

      report.passed?.should be_true
      requests.map { |request| request_messages(request).size }.should eq([3, 3])
      request_messages(requests.first).first["content"].as_s.should contain("You are the policy reviewer.")
      request_messages(requests.first).first["content"].as_s.should_not contain("Accept equivalent")
    end
  end

  it "records abstentions without counting them as passes or failures" do
    ChatSpec.with_server(review(verdicts("unknown"))) do
      report = EvaluatorSpecReviewer.run(dataset: answer_cases)

      report.first.status.should eq("unassessed")
      report.counts["unassessed"].should eq(1)
      report.pass_rate.should eq(0)
    end
  end

  it "does not hide missing, extra, or invalid evaluator answers" do
    answers = [review({} of String => String), review({unexpected: {verdict: "pass"}}),
               review(verdicts("maybe", "Unclear"))]
    ChatSpec.with_server(answers) do
      3.times do
        report = EvaluatorSpecReviewer.run(dataset: answer_cases)

        report.first.status.should eq("error")
        report.first.evaluations.first.error.should be_a(Exception)
      end
    end
  end

  it "records evaluator request failures and still assesses later cases" do
    ChatSpec.with_server(FakeLLM.error(500, "Unavailable")) do
      report = EvaluatorSpecReviewer.run(dataset: answer_cases, repetitions: 2)

      report.map(&.status).should eq(%w[error error])
      report.first.evaluations.first.name.should eq("correct")
    end
  end

  it "does not overwrite an Agent output schema" do
    ChatSpec.with_server(review(verdicts)) do |requests|
      report = EvaluatorSpecSchemaEvaluation.run(dataset: answer_cases)

      report.first.evaluations.first.error.try(&.message).to_s.should contain("schema")
      requests.should be_empty
    end
  end

  it "keeps evaluator errors distinct from failed application assertions" do
    ChatSpec.with_server(review(verdicts("fail"))) do
      report = EvaluatorSpecWrongAnswer.run(dataset: answer_cases)

      report.first.status.should eq("failed")
      report.first.assertion_failure.should be_a(CrystalLLM::Evaluation::Assertions::Failure)
      report.first.evaluations.first.status.should eq("failed")
      report.first.error.should be_nil
    end
  end

  describe "with decision models" do
    it "routes a decision model to native judgments and retains its probability" do
      EvalSpec.with_judge_server(EvalSpec.judgment(correct: 0.85)) do |requests|
        EvaluatorSpecDecisionModel.evaluator(CrystalLLM.models.find(EvalSpec::JUDGE_MODEL))
        report = EvaluatorSpecDecisionModel.run(dataset: answer_cases)

        value = report.first.evaluations.first.value
        value.should be_a(CrystalLLM::Probability)
        value.as(CrystalLLM::Probability).probability.should eq(0.85)
        report.first.status.should eq("measured")
        report.passed?.should be_false
        FakeOps.body(requests.first)["input"]["actual"].should eq("HELLO")
      end
    end

    it "uses a Judge class questions without repeating their definitions" do
      EvalSpec.with_judge_server(EvalSpec.judgment(correct: 0.85)) do |requests|
        EvaluatorSpecJudgeThreshold.run(dataset: answer_cases).passed?.should be_true
        FakeOps.body(requests.first)["questions"]["correct"].should eq("Agrees with the reference")
      end
    end

    it "does not treat probabilities below the explicit threshold as passes" do
      EvalSpec.with_judge_server(EvalSpec.judgment(correct: 0.85)) do
        EvaluatorSpecJudgeStrict.evaluation(:correct, minimum: 0.9)

        EvaluatorSpecJudgeStrict.run(dataset: answer_cases).first.status.should eq("failed")
      end
    end

    it "rejects conflicting question declarations before making a request" do
      EvalSpec.with_judge_server(EvalSpec.judgment(correct: 0.85)) do |requests|
        expect_raises(ArgumentError, /Duplicate Judge question/) { EvaluatorSpecJudgeQuestions.run(dataset: answer_cases) }
        requests.should be_empty
      end
    end

    it "supports a separate evaluator for an individual criterion" do
      EvalSpec.with_servers([review(verdicts)], [EvalSpec.judgment(correct_decision: 0.85)]) do |chats, judgments|
        EvaluatorSpecSeparateEvaluator.evaluation(:correct_decision, "Matches reference",
          evaluator: CrystalLLM.models.find(EvalSpec::JUDGE_MODEL))
        report = EvaluatorSpecSeparateEvaluator.run(dataset: answer_cases)

        report.first.evaluations.map(&.name).should eq(%w[correct correct_decision])
        report.first.evaluations.first.passed?.should be_true
        report.first.evaluations.last.status.should eq("measured")
        (chats.size + judgments.size).should eq(2)
      end
    end
  end
end
