# ported from spec/ruby_llm/protocols/openai/decisions_spec.rb and
# spec/ruby_llm/providers/openai_judgments_spec.rb @ ruby_llm 2.3.0
#
# Questions are built from their definitions with `JudgeSpec.questions`.
require "../responses_helper"
require "../../support/judge_helpers"

private def j(text : String) : JSON::Any
  ResponsesSpec.json(text)
end

private MODEL = "gpt-6-luna"

private QUESTIONS = %({
  "urgent": {"type": "probability", "instructions": "Is this urgent?"},
  "team": {"type": "choice", "instructions": "Which team?",
           "criteria": {"Billing & payments": null, "other": "Other"}},
  "severity": {"type": "score", "instructions": "How severe?", "criteria": ["Minor", ["Major", "Blocking"]]}
})

private BODY = %({
  "model": "gpt-6-luna-2026-09-22",
  "answers": [
    {"type": "predicate", "name": "urgent", "probability": 0.9},
    {"type": "choice", "name": "team", "choice": "Billing & payments", "confidence": 0.8,
     "probabilities": [{"value": "other", "probability": 0.1}, {"value": "Billing & payments", "probability": 0.9}]},
    {"type": "score", "name": "severity", "score": 0.2, "confidence": 0.7,
     "probabilities": [{"value": 0, "label": "0", "probability": 0.8}, {"value": 1, "label": "1", "probability": 0.2}]}
  ],
  "usage": {"input_tokens": 120, "output_tokens": 3, "input_tokens_details": {"cached_tokens": 20}}
})

private def protocol(provider = ResponsesSpec.openai) : CrystalLLM::Protocols::OpenAI::Decisions
  CrystalLLM::Protocols::OpenAI::Decisions.new(provider, ResponsesSpec.model(MODEL))
end

private def render(input : JSON::Any | String | Nil = "Help", *, questions : String = QUESTIONS,
                   with attachments : Array(CrystalLLM::Attachment) = [] of CrystalLLM::Attachment,
                   provider_options : String = "{}", provider = ResponsesSpec.openai) : JSON::Any
  JSON::Any.new(protocol(provider).render_judgment_payload(input, questions: JudgeSpec.questions(questions), model: MODEL,
    with: attachments, provider_options: j(provider_options).as_h))
end

private def parse(body : JSON::Any | String, questions : String = QUESTIONS) : CrystalLLM::Judgment
  response = CrystalLLM::Transport::Response.new(status: 200, body: body)
  protocol.parse_judgment_response(response, questions: JudgeSpec.questions(questions))
end

# BODY changed by a block that receives its fields.
private def body(&) : JSON::Any
  fields = j(BODY).as_h
  yield fields
  JSON::Any.new(fields)
end

private def image(**options) : CrystalLLM::Attachment
  CrystalLLM::Attachment.new(Path[ResponsesSpec::FIXTURES, "ruby.png"], **options)
end

private def data_uri : String
  "data:image/png;base64,#{Base64.strict_encode(File.read(Path[ResponsesSpec::FIXTURES, "ruby.png"]))}"
end

describe CrystalLLM::Protocols::OpenAI::Decisions do
  it "renders ordered questions with the Decisions vocabulary" do
    payload = render

    payload["model"].should eq("gpt-6-luna")
    payload["input"].should eq("Help")
    payload["questions"].should eq(j(%([
      {"type": "predicate", "name": "urgent", "instructions": "Is this urgent?"},
      {"type": "choice", "name": "team", "instructions": "Which team?",
       "choices": [{"value": "Billing & payments"}, {"value": "other", "description": "Other"}]},
      {"type": "score", "name": "severity", "instructions": "How severe?",
       "levels": [{"label": "0", "description": "Minor"}, {"label": "1", "description": "[\\"Major\\",\\"Blocking\\"]"}]}
    ])))
  end

  it "reads the criteria of a question under the key its type declares them with" do
    questions = %({"team": {"type": "choice", "options": {"a": null}},
                   "severity": {"type": "score", "levels": ["Low", "High"]}})

    rendered = render(questions: questions)["questions"]

    rendered[0]["choices"].should eq(j(%([{"value": "a"}])))
    rendered[1]["levels"].should eq(j(%([{"label": "0", "description": "Low"},
                                         {"label": "1", "description": "High"}])))
  end

  it "sends structured input and descriptions as JSON text" do
    questions = %({"team": {"type": "choice", "instructions": {"ask": "Which team?"},
                            "criteria": {"billing": {"handles": ["Refunds"]}, "other": null}}})

    payload = render(j(%({"message": "Help"})), questions: questions)

    payload["input"].should eq(%({"message":"Help"}))
    payload["questions"][0]["instructions"].should eq(%({"ask":"Which team?"}))
    payload["questions"][0]["choices"].should eq(j(%([{"value": "billing",
      "description": "{\\"handles\\":[\\"Refunds\\"]}"}, {"value": "other"}])))
  end

  it "adds yes and no descriptions to the predicate instructions" do
    question = %({"urgent": {"type": "probability", "instructions": "Is this urgent?",
                             "criteria": {"yes": "A deadline today", "false": null}}})
    implicit = %({"urgent": {"type": "probability", "criteria": {"no": "No deadline"}}})

    render(questions: question)["questions"][0]["instructions"].should eq("Is this urgent?\nYes: A deadline today")
    render(questions: implicit)["questions"][0]["instructions"].should eq("No: No deadline")
  end

  it "sends images inline in a message with the input text" do
    render("Classify this page", with: [image])["input"].should eq(j(%([{"type": "message", "role": "user",
      "content": [{"type": "input_text", "text": "Classify this page"},
                  {"type": "input_image", "image_url": #{data_uri.to_json}}]}])))
    render(nil, with: [image])["input"][0]["content"].should eq(j(%([{"type": "input_image",
      "image_url": #{data_uri.to_json}}])))
    render("", with: [image])["input"][0]["content"].should eq(j(%([{"type": "input_image",
      "image_url": #{data_uri.to_json}}])))
    render(nil, with: [image(resolution: "low")])["input"][0]["content"].should eq(j(%([{"type": "input_image",
      "image_url": #{data_uri.to_json}, "detail": "low"}])))
    render(nil, with: [image(resolution: "original")])["input"][0]["content"].should eq(j(%([{
      "type": "input_image", "image_url": #{data_uri.to_json}, "detail": "original"}])))
    render(nil, with: [image(resolution: "original")], provider: ResponsesSpec.other)["input"][0]["content"][0]["detail"]
      .should eq("high")
  end

  it "downloads image URLs to send them inline" do
    handler = ->(context : HTTP::Server::Context, _count : Int32) do
      context.response.content_type = "image/png"
      context.response.print("png")
    end
    TransportSpec.with_server(handler) do |base, _requests|
      content = render(nil, with: [CrystalLLM::Attachment.new("#{base}/receipt.png")])["input"][0]["content"]

      content.should eq(j(%([{"type": "input_image",
                              "image_url": "data:image/png;base64,#{Base64.strict_encode("png")}"}])))
    end
  end

  it "sends uploaded images by file ID and rejects attachments Decisions cannot express" do
    uploaded = CrystalLLM::Attachment.new(
      CrystalLLM::UploadedFile.new(id: "file-123", filename: "receipt.png", mime_type: "image/png"))
    document = CrystalLLM::Attachment.new(IO::Memory.new("%PDF-1.4"), filename: "contract.pdf")

    render(nil, with: [uploaded])["input"][0]["content"].should eq(j(%([{"type": "input_image",
                                                                        "file_id": "file-123"}])))
    expect_raises(CrystalLLM::UnsupportedAttachmentError, /application\/pdf/) { render(with: [document]) }
  end

  it "leaves question limits and missing instructions to the API" do
    many = (0...65).to_h { |n| {n.to_s, {type: "probability", instructions: "Is this urgent?"}} }.to_json
    single = %({"team": {"type": "choice", "instructions": "Which team?", "criteria": {"a": null}}})
    bare = %({"urgent": {"type": "probability"}})

    render(questions: many)["questions"].as_a.size.should eq(65)
    render(questions: single)["questions"][0]["choices"].should eq(j(%([{"value": "a"}])))
    render(questions: bare)["questions"].should eq(j(%([{"type": "predicate", "name": "urgent"}])))
  end

  it "prevents provider options from replacing the questions, model, or input behind the parser" do
    %w[questions input model].each do |key|
      expect_raises(ArgumentError, /Use the judgment arguments instead of provider_options for #{key}/) do
        render(provider_options: {key => {} of String => String}.to_json)
      end
    end
    render(provider_options: %({"service_tier": "flex"}))["service_tier"].should eq("flex")
  end

  it "parses answers in question order into declared names and option types" do
    judgment = parse(j(BODY))

    judgment.answers.keys.should eq(%w[urgent team severity])
    judgment["urgent"].as(CrystalLLM::Probability).probability.should eq(0.9)
    judgment[:team].as(CrystalLLM::Choice).choice.should eq("Billing & payments")
    judgment["team"].as(CrystalLLM::Choice).probabilities.to_a
      .should eq([{"Billing & payments", 0.9}, {"other", 0.1}])
    judgment["team"].as(CrystalLLM::Choice).confidence.should eq(0.8)
    judgment["severity"].as(CrystalLLM::Score).score.should eq(0.2)
    judgment["severity"].as(CrystalLLM::Score).levels.should eq(j(%(["Minor", ["Major", "Blocking"]])).as_a)
    judgment["severity"].as(CrystalLLM::Score).probabilities.should eq({0 => 0.8, 1 => 0.2})
    judgment["severity"].as(CrystalLLM::Score).confidence.should eq(0.7)
    judgment.model.should eq("gpt-6-luna-2026-09-22")
    [judgment.tokens.input, judgment.tokens.output, judgment.tokens.cache_read].should eq([100, 3, 20])
    judgment.raw.should be_a(CrystalLLM::Transport::Response)
  end

  it "keeps the other answers when a question is refused" do
    judgment = parse(body do |fields|
      fields["answers"] = JSON::Any.new([j(%({"type": "refusal", "name": "urgent"}))] + fields["answers"].as_a.skip(1))
    end)

    judgment.answers.keys.should eq(%w[urgent team severity])
    judgment["urgent"].should be_a(CrystalLLM::Refusal)
    judgment["urgent"].as(CrystalLLM::Refusal).type.should eq("refusal")
    judgment["team"].as(CrystalLLM::Choice).choice.should eq("Billing & payments")
    judgment["severity"].as(CrystalLLM::Score).score.should eq(0.2)
  end

  it "raises when a distribution leaves out a declared option or names an unknown one" do
    distribution = ->(index : Int32, change : Array(JSON::Any) -> Array(JSON::Any)) do
      body do |fields|
        answers = fields["answers"].as_a.dup
        answer = answers[index].as_h
        answers[index] = JSON::Any.new(answer.merge({"probabilities" => JSON::Any.new(change.call(answer["probabilities"].as_a))}))
        fields["answers"] = JSON::Any.new(answers)
      end
    end
    sales = j(%({"value": "sales", "probability": 0.0}))

    [distribution.call(1, ->(entries : Array(JSON::Any)) { entries.first(1) }),
     distribution.call(2, ->(entries : Array(JSON::Any)) { entries.first(1) }),
     distribution.call(1, ->(entries : Array(JSON::Any)) { entries + [sales] })].each do |invalid|
      expect_raises(CrystalLLM::Error, /OpenAI Decisions returned an invalid judgment/) { parse(invalid) }
    end
  end

  it "pairs answers with questions by name when they arrive in another order" do
    judgment = parse(body { |fields| fields["answers"] = JSON::Any.new(fields["answers"].as_a.reverse) })

    judgment.answers.keys.should eq(%w[urgent team severity])
    judgment["urgent"].as(CrystalLLM::Probability).probability.should eq(0.9)
    judgment["team"].as(CrystalLLM::Choice).choice.should eq("Billing & payments")
    judgment["severity"].as(CrystalLLM::Score).score.should eq(0.2)
  end

  it "records reasoning tokens and tolerates missing usage" do
    reasoning = body do |fields|
      fields["usage"] = JSON::Any.new(fields["usage"].as_h.merge(j(%({"output_tokens_details":
        {"reasoning_tokens": 2}})).as_h))
    end

    parse(reasoning).tokens.thinking.should eq(2)
    parse(body(&.delete("usage"))).tokens.input.should be_nil
  end

  it "turns a malformed body into a CrystalLLM error" do
    answers = j(BODY)["answers"].as_a
    invalid = [
      JSON::Any.new("Internal error"),
      body(&.delete("answers")),
      body(&.delete("model")),
      body { |fields| fields["answers"] = JSON::Any.new(answers.first(2)) },
      body { |fields| fields["answers"] = JSON::Any.new(answers.map { |answer| JSON::Any.new(answer.as_h.reject("name")) }) },
      body do |fields|
        fields["answers"] = JSON::Any.new([answers[0], JSON::Any.new(answers[1].as_h.merge({"choice" => JSON::Any.new("sales")})),
                                           answers[2]])
      end,
      body do |fields|
        fields["answers"] = JSON::Any.new([JSON::Any.new(answers[0].as_h.merge({"probability" => JSON::Any.new("high")})),
                                           answers[1], answers[2]])
      end,
      body do |fields|
        fields["answers"] = JSON::Any.new([answers[0], answers[1], JSON::Any.new(answers[2].as_h.merge(
          j(%({"probabilities": [{"label": "7", "probability": 1.0}]})).as_h))])
      end,
    ]

    invalid.each do |invalid_body|
      error = expect_raises(CrystalLLM::Error, /OpenAI Decisions returned an invalid judgment/) { parse(invalid_body) }
      error.response.should_not be_nil
    end
  end
end

describe CrystalLLM::Providers::OpenAI do
  questions = %({"urgent": {"type": "probability", "instructions": "Does this need attention today?"}})

  it "routes judgments to Decisions even when chat uses a configured protocol" do
    answer = %({"model": "gpt-6-luna", "answers": [{"type": "predicate", "name": "urgent", "probability": 0.2}],
                "usage": {"input_tokens": 10, "output_tokens": 1}})
    ResponsesSpec.with_server(answer) do |base, requests|
      config = ResponsesSpec.config(base)
      config.openai_protocol = "chat_completions"
      provider = CrystalLLM::Providers::OpenAI.new(config)

      judgment = provider.judge("Help", model: ResponsesSpec.model(MODEL), questions: JudgeSpec.questions(questions))

      judgment["urgent"].as(CrystalLLM::Probability).probability.should eq(0.2)
      requests.map(&.resource).should eq(["/v1/decisions"])
    end
  end

  it "judges through the OpenAI connection and accounts for the usage" do
    answer = %({"model": "gpt-6-luna", "answers": [{"type": "predicate", "name": "urgent", "probability": 0.9}],
                "usage": {"input_tokens": 40, "output_tokens": 1}})
    ResponsesSpec.with_server(answer) do |base, requests|
      model = CrystalLLM::Model.build(id: MODEL, name: MODEL, provider: "openai", pricing: j(%({"text_tokens":
        {"standard": {"input_per_million": 1.0, "output_per_million": 2.0}}})).as_h)

      result = ResponsesSpec.openai(base).judge("Please help today.", model: model, questions: JudgeSpec.questions(questions))

      requests.first.headers["Authorization"].should eq("Bearer test")
      j(requests.first.body).should eq(j(%({"model": "gpt-6-luna", "input": "Please help today.",
        "questions": [{"type": "predicate", "name": "urgent", "instructions": "Does this need attention today?"}]})))
      result["urgent"].as(CrystalLLM::Probability).probability.should eq(0.9)
      result.tokens.input.should eq(40)
      result.tokens.output.should eq(1)
      result.cost.total.should eq(CrystalLLM::Cost.new(tokens: result.tokens, model: model).total)
      result.crystal_llm_usage_entries.map(&.operation).should eq(["judgment"])
    end
  end

  it "bills the attempt of a judgment it could not read" do
    answer = %({"model": "gpt-6-luna", "answers": [], "usage": {"input_tokens": 40, "output_tokens": 1}})
    ResponsesSpec.with_server(answer) do |base, _requests|
      entries = [] of CrystalLLM::Accounting::Usage::Entry
      ledger = ResponsesSpec::Ledger.new(entries)
      CrystalLLM::Accounting::Usage.ledger = ledger

      expect_raises(CrystalLLM::Error, /OpenAI Decisions returned an invalid judgment/) do
        ResponsesSpec.openai(base).judge("Help", model: ResponsesSpec.model(MODEL), questions: JudgeSpec.questions(questions))
      end
      entries.map(&.status).should eq(["failed"])
      entries.first.tokens.not_nil!.input.should eq(40)
    end
  end

  it "reports normalized OpenAI errors" do
    ResponsesSpec.with_server(%({"error": {"message": "Incorrect API key provided"}}), status: 401) do |base, _requests|
      expect_raises(CrystalLLM::UnauthorizedError, "Incorrect API key provided") do
        ResponsesSpec.openai(base).judge("Help", model: ResponsesSpec.model(MODEL), questions: JudgeSpec.questions(questions))
      end
    end
  end
end
