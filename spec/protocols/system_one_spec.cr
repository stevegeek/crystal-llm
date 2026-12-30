# ported from spec/ruby_llm/protocols/system_one_spec.rb @ ruby_llm 2.3.0
#
# Questions are built from their definitions with `JudgeSpec.questions`.
require "../spec_helper"
require "../support/compatible_providers"
require "../support/judge_helpers"

private MODEL = "jev-latest"

private QUESTIONS = %({
  "urgent": {"type": "probability"},
  "team": {"type": "choice", "criteria": {"Billing & payments": null, "other": "Other"}},
  "severity": {"type": "score", "criteria": ["Minor", ["Major", "Blocking"]]}
})

private BODY = %({
  "model": "jev-1.13.0",
  "answers": {
    "urgent": {"type": "noul", "noul": 0.9},
    "team": {"type": "choice", "choice": "Billing & payments", "confidence": 0.8,
             "probabilities": {"Billing & payments": 0.9, "other": 0.1}},
    "severity": {"type": "score", "score": 0.1, "confidence": 0.8,
                 "legend": {"1": ["Major", "Blocking"], "0": "Minor"},
                 "probabilities": {"1": 0.1, "0": 0.9}}
  },
  "usage": {"input_tokens": 100, "output_tokens": 20}
})

private def typesafe : CrystalLLM::Providers::TypeSafe
  CrystalLLM::Providers::TypeSafe.new(CompatSpec.config { |config| config.typesafe_api_key = "test" })
end

private def protocol : CrystalLLM::Protocols::SystemOne
  CrystalLLM::Protocols::SystemOne.new(typesafe, CompatSpec.model(MODEL, "typesafe"))
end

private def render(input : JSON::Any | String | Nil = "Help", *, questions : String = QUESTIONS,
                   provider_options : String = "{}") : JSON::Any
  JSON::Any.new(protocol.render_judgment_payload(input, questions: JudgeSpec.questions(questions), model: MODEL,
    provider_options: json_hash(provider_options)))
end

private def parse(body : JSON::Any, questions : String = QUESTIONS) : CrystalLLM::Judgment
  protocol.parse_judgment_response(CompatSpec.response(body), questions: JudgeSpec.questions(questions))
end

# BODY changed by a block that receives it.
private def body(&) : JSON::Any
  data = JSON.parse(BODY)
  yield data
  data
end

describe CrystalLLM::Protocols::SystemOne do
  it "renders normalized questions with the native request vocabulary" do
    payload = render(JSON.parse(%({"message": "Help"})))

    payload["model"].should eq(MODEL)
    payload["state"].should eq(JSON.parse(%({"message": "Help"})))
    payload["questions"]["urgent"].should eq(JSON.parse(%({"type": "noul"})))
    payload["questions"]["team"].should eq(
      JSON.parse(%({"type": "choice", "criteria": {"Billing & payments": null, "other": "Other"}})))
    payload["questions"]["severity"].should eq(
      JSON.parse(%({"type": "score", "criteria": ["Minor", ["Major", "Blocking"]]})))
  end

  it "maps yes/no descriptions to the native boolean criteria" do
    payload = render(questions: %({"urgent": {"type": "probability", "instructions": "Urgent?",
      "criteria": {"yes": {"deadline": "today"}, "no": null}}}))

    payload["questions"]["urgent"].should eq(JSON.parse(
      %({"type": "noul", "instructions": "Urgent?", "criteria": {"true": {"deadline": "today"}, "false": null}})))
  end

  it "reads the criteria of a choice and a score under the names their definitions use" do
    payload = render(questions: %({"team": {"type": "choice", "options": {"billing": "Payments"}},
      "severity": {"type": "score", "levels": ["Minor", "Major"]}}))

    payload["questions"]["team"]["criteria"].should eq(JSON.parse(%({"billing": "Payments"})))
    payload["questions"]["severity"]["criteria"].should eq(JSON.parse(%(["Minor", "Major"])))
  end

  it "leaves option and level limits to System One" do
    options = (0...256).to_h { |n| {n.to_s, nil} }.to_json
    levels = Array.new(11, "A level").to_json
    payload = render(questions: %({"team": {"type": "choice", "criteria": #{options}},
      "score": {"type": "score", "criteria": #{levels}}}))

    payload["questions"]["team"]["criteria"].size.should eq(256)
    payload["questions"]["score"]["criteria"].size.should eq(11)
  end

  it "prevents provider options from replacing the questions, model, or input behind the parser" do
    %w[questions state model].each do |key|
      expect_raises(ArgumentError, /judgment arguments/) do
        render(provider_options: %({#{key.to_json}: {}}))
      end
    end
  end

  it "merges other provider options over the payload" do
    render(provider_options: %({"trace": true}))["trace"].should eq(true)
  end

  it "takes no attachments" do
    expect_raises(CrystalLLM::UnsupportedAttachmentError, /image\/png/) do
      protocol.render_judgment_payload("Help", questions: JudgeSpec.questions(QUESTIONS), model: MODEL,
        with: [CompatSpec.image])
    end
  end

  it "posts judgments to v1/systemone and lists models at v1/models" do
    protocol.judgment_url.should eq("v1/systemone")
    protocol.models_url.should eq("v1/models")
  end

  it "preserves the other answers when a provider refuses one question" do
    result = parse(body { |data| data["answers"].as_h["team"] = JSON.parse(%({"type": "refusal"})) })

    result["team"].should be_a(CrystalLLM::Refusal)
    result["urgent"].as(CrystalLLM::Probability).probability.should eq(0.9)
    result.tokens.input.should eq(100)
  end

  it "parses all result fields" do
    response = CompatSpec.response(JSON.parse(BODY))
    result = protocol.parse_judgment_response(response, questions: JudgeSpec.questions(QUESTIONS))

    result.model.should eq("jev-1.13.0")
    result.raw.as(CrystalLLM::Transport::Response).should be(response)
    result["urgent"].as(CrystalLLM::Probability).probability.should eq(0.9)
    team = result[:team].as(CrystalLLM::Choice)
    team.choice.should eq("Billing & payments")
    team.probabilities.should eq({"Billing & payments" => 0.9, "other" => 0.1})
    team.confidence.should eq(0.8)
    severity = result[:severity].as(CrystalLLM::Score)
    severity.score.should eq(0.1)
    severity.levels.map(&.to_json).should eq([%("Minor"), %(["Major","Blocking"])])
    severity.probabilities.keys.should eq([0, 1])
    severity.probabilities.should eq({0 => 0.9, 1 => 0.1})
    result.tokens.input.should eq(100)
    result.tokens.output.should eq(20)
    result.tokens.input.should eq(100)
    result.tokens.cache_read.should be_nil
    result.tokens.reported_cost.should be_nil
  end

  it "raises an error with the response when the answers do not map onto the questions" do
    broken = [
      body { |data| data["answers"].as_h.delete("urgent") },
      body { |data| data["answers"]["team"].as_h["choice"] = JSON::Any.new("unknown") },
      body { |data| data["answers"]["team"]["probabilities"].as_h.delete("other") },
      body { |data| data["answers"]["severity"]["legend"].as_h.delete("0") },
      body { |data| data["answers"].as_h["severity"] = JSON::Any.new(0.1) },
      body { |data| data.as_h["answers"] = JSON::Any.new([] of JSON::Any) },
      body { |data| data["answers"]["urgent"].as_h["noul"] = JSON::Any.new("high") },
    ]

    broken.each do |data|
      response = CompatSpec.response(data)
      error = expect_raises(CrystalLLM::Error, /System One returned an invalid judgment/) do
        protocol.parse_judgment_response(response, questions: JudgeSpec.questions(QUESTIONS))
      end
      error.response.should be(response)
    end
  end

  it "preserves unknown usage rather than replacing it with zero" do
    result = parse(body { |data| data.as_h["usage"] = JSON::Any.new({} of String => JSON::Any) })

    result.tokens.input.should be_nil
    parse(body { |data| data.as_h.delete("usage") }).tokens.output.should be_nil
  end

  it "normalizes validation error details" do
    response = CompatSpec.response(
      JSON.parse(%({"detail": [{"loc": ["body", "questions", "urgent"], "msg": "Invalid question"}]})), status: 422)

    protocol.parse_error_response(response).should be_nil
    typesafe.parse_error(response).should eq("body.questions.urgent: Invalid question")
  end

  it "reads the message of an error detail object" do
    response = CompatSpec.response(
      JSON.parse(%({"detail": {"message": "Your organization has no available TypeSafe API credits"}})), status: 402)

    typesafe.parse_error(response).should eq("Your organization has no available TypeSafe API credits")
  end

  it "passes an error detail string through" do
    typesafe.parse_error(CompatSpec.response(JSON.parse(%({"detail": "Overloaded"})), status: 529))
      .should eq("Overloaded")
    typesafe.parse_error(CompatSpec.response(%({"detail": "Overloaded"}), status: 529)).should eq("Overloaded")
    protocol.parse_error_response(CompatSpec.response("not json", status: 500)).should be_nil
    protocol.parse_error_response(CompatSpec.response(JSON.parse("[1]"), status: 500)).should be_nil
  end

  it "parses catalog facts without inventing limits or pricing" do
    catalog = CompatSpec.response(JSON.parse(%({"models": [{"name": "jev-latest",
      "description": "System One model", "release_date": "2026-09-10T18:38:01Z"}, {"name": "jev-bare"}]})))
    entries = protocol.parse_list_models_response(catalog, "typesafe")
    entry = entries.first

    entry.id.should eq(MODEL)
    entry.provider.should eq("typesafe")
    entry.type.should eq("judgment")
    entry.supports?(:judgment).should be_true
    entry.context_window.should be_nil
    entry.pricing.to_h.should be_empty
    entry.created_at.should eq(Time.utc(2026, 9, 10, 18, 38, 1))
    entry.metadata["description"].should eq("System One model")
    entries.last.metadata.has_key?("description").should be_false
    protocol.parse_list_models_response(CompatSpec.response(JSON.parse("{}")), "typesafe").should be_empty
  end
end
