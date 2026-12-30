# ported from spec/ruby_llm/protocols/gemini/decisions_spec.rb @ ruby_llm 2.3.0.
# Questions are built from their definitions with `JudgeSpec.questions`.

require "../interactions_helper"
require "../../support/judge_helpers"

private def j(text : String) : JSON::Any
  InteractionsSpec.json(text)
end

private MODEL = InteractionsSpec::JUDGMENT_MODEL

private QUESTIONS = %({
  "urgent": {"type": "probability", "instructions": "Is this urgent?"},
  "team": {"type": "choice", "instructions": "Which team?",
           "criteria": {"Billing & payments": null, "other": "Other"}},
  "severity": {"type": "score", "instructions": "How severe?", "criteria": ["Minor", "Major"]}
})

private BODY = %({
  "answers": {
    "severity": {"type": "score", "score": 0.2, "confidence": 0.8, "legend": {"1": "Major", "0": "Minor"},
                 "probabilities": {"1": 0.2, "0": 0.8}},
    "team": {"type": "choice", "choice": "Billing & payments", "confidence": 0.9,
             "probabilities": {"other": 0.1, "Billing & payments": 0.9}},
    "urgent": {"type": "noul", "noul": 0.9, "confidence": 0.9}
  },
  "usage": {"total_input_tokens": 120}
})

private def protocol : CrystalLLM::Protocols::Gemini::Decisions
  CrystalLLM::Protocols::Gemini::Decisions.new(InteractionsSpec.provider, InteractionsSpec.model(MODEL))
end

private def render(input : JSON::Any | String | Nil = "Help", *, questions : String = QUESTIONS,
                   with attachments : Array(CrystalLLM::Attachment) = [] of CrystalLLM::Attachment,
                   provider_options : String = "{}") : JSON::Any
  JSON::Any.new(protocol.render_judgment_payload(input, questions: JudgeSpec.questions(questions), model: MODEL,
    with: attachments, provider_options: j(provider_options).as_h))
end

# The input rendered for *attachments* alone.
private def input_for(*attachments : CrystalLLM::Attachment) : Array(JSON::Any)
  render(nil, with: attachments.to_a)["input"].as_a
end

private def parse(body : JSON::Any | String, questions : String = QUESTIONS) : CrystalLLM::Judgment
  response = CrystalLLM::Transport::Response.new(status: 200, body: body)
  protocol.parse_judgment_response(response, questions: JudgeSpec.questions(questions))
end

# BODY with its answers changed by a block that receives them.
private def body(&) : JSON::Any
  fields = j(BODY).as_h
  yield fields["answers"].as_h
  JSON::Any.new(fields)
end

describe CrystalLLM::Protocols::Gemini::Decisions do
  it "renders named questions with the Decisions vocabulary" do
    protocol.judgment_url.should eq("decisions")
    render.should eq(j(%({
      "model": "models/#{MODEL}", "input": "Help", "questions": {
        "urgent": {"type": "noul", "instructions": "Is this urgent?"},
        "team": {"type": "choice", "instructions": "Which team?",
                 "criteria": {"Billing & payments": "", "other": "Other"}},
        "severity": {"type": "score", "instructions": "How severe?", "criteria": ["Minor", "Major"]}
      }
    })))
  end

  it "names the model once however it is given" do
    payload = protocol.render_judgment_payload("Help", questions: JudgeSpec.questions(QUESTIONS), model: "models/#{MODEL}")

    payload["model"].should eq("models/#{MODEL}")
  end

  it "reads the criteria of a question under the key its type declares them with" do
    questions = %({"team": {"type": "choice", "options": {"a": null}},
                   "severity": {"type": "score", "levels": ["Minor", "Major"]}})

    payload = render(questions: questions)

    payload["questions"]["team"]["criteria"].should eq(j(%({"a": ""})))
    payload["questions"]["severity"]["criteria"].should eq(j(%(["Minor", "Major"])))
  end

  it "sends structured input and question descriptions as JSON text" do
    questions = %({"team": {"type": "choice", "instructions": {"ask": "Which team?"},
                            "criteria": {"billing": {"handles": ["Refunds"]}, "other": null}}})

    payload = render(j(%({"message": "Help"})), questions: questions)

    payload["input"].should eq(%({"message":"Help"}))
    payload["questions"]["team"]["instructions"].should eq(%({"ask":"Which team?"}))
    payload["questions"]["team"]["criteria"].should eq(j(%({"billing": "{\\"handles\\":[\\"Refunds\\"]}", "other": ""})))
    render(j(%(["Help", "Now"])))["input"].should eq(%(["Help","Now"]))
  end

  it "maps yes/no criteria and structured score levels to the native format" do
    questions = %({"urgent": {"type": "probability", "criteria": {"yes": {"deadline": "today"}, "false": null}},
                   "severity": {"type": "score", "criteria": ["Minor", ["Major", "Blocking"]]}})

    payload = render(questions: questions)

    payload["questions"]["urgent"]["criteria"].should eq(
      j(%({"true_description": "{\\"deadline\\":\\"today\\"}", "false_description": ""})))
    payload["questions"]["severity"]["criteria"].should eq(j(%(["Minor", "[\\"Major\\",\\"Blocking\\"]"])))
  end

  it "maps true/false aliases to probability descriptions without changing choice option names" do
    questions = %({"urgent": {"type": "probability", "criteria": {"true": "Today", "no": "Later"}},
                   "answer": {"type": "choice", "criteria": {"true": "Correct", "false": "Incorrect"}}})

    payload = render(questions: questions)

    payload["questions"]["urgent"]["criteria"].should eq(
      j(%({"true_description": "Today", "false_description": "Later"})))
    payload["questions"]["answer"]["criteria"].should eq(j(%({"true": "Correct", "false": "Incorrect"})))
  end

  it "sends inline images with optional text" do
    image = InteractionsSpec.png
    image_part = j({type: "image", mime_type: "image/png",
                    data: Base64.strict_encode(File.read(Path[InteractionsSpec::FIXTURES, "ruby.png"]))}.to_json)

    render("Classify this", with: [image])["input"].should eq(
      JSON::Any.new([j(%({"type": "text", "text": "Classify this"})), image_part]))
    render(nil, with: [image])["input"].should eq(JSON::Any.new([image_part]))
    render("", with: [image])["input"].should eq(JSON::Any.new([image_part]))
  end

  it "preserves image resolution and maps original to the highest resolution" do
    %w[low medium high ultra_high original].each do |resolution|
      expected = resolution == "original" ? "ultra_high" : resolution

      input_for(InteractionsSpec.png(resolution: resolution)).first["resolution"].should eq(expected)
    end
    input_for(InteractionsSpec.png).first.as_h.has_key?("resolution").should be_false
  end

  it "uses image URLs and uploaded file URIs without downloading the bytes" do
    uri = "https://generativelanguage.googleapis.com/v1beta/files/receipt"
    uploaded = CrystalLLM::Attachment.new(
      CrystalLLM::UploadedFile.new(id: "files/receipt", uri: uri, filename: "receipt.png", mime_type: "image/png"))
    remote = CrystalLLM::Attachment.new("https://example.com/image.png", mime_type: "image/png")

    input_for(uploaded, remote).should eq(j([
      {type: "image", mime_type: "image/png", uri: uri},
      {type: "image", mime_type: "image/png", uri: "https://example.com/image.png"},
    ].to_json).as_a)
  end

  it "sends audio, video, and PDFs as their own parts, and text files as text" do
    files = [{InteractionsSpec.wav, "audio"}, {InteractionsSpec.mp4, "video"}, {InteractionsSpec.pdf, "document"}]
    notes = CrystalLLM::Attachment.new(Path[InteractionsSpec::FIXTURES, "ruby.txt"])

    input = render(nil, with: files.map(&.first) + [notes])["input"].as_a

    input.first(3).should eq(files.map do |(file, type)|
      j({type: type, mime_type: file.mime_type, data: file.encoded}.to_json)
    end)
    input.first(3).map(&.["mime_type"]).should eq(%w[audio/wav video/mp4 application/pdf])
    input.last.should eq(j({type: "text", text: notes.content}.to_json))
  end

  it "sends the resolution of videos and PDFs, up to the highest they take" do
    {"low" => "low", "original" => "high", "ultra_high" => "high"}.each do |resolution, sent|
      input_for(InteractionsSpec.mp4(resolution: resolution)).first["resolution"].should eq(sent)
    end
    {"medium" => "medium", "original" => "high"}.each do |resolution, sent|
      input_for(InteractionsSpec.pdf(resolution: resolution)).first["resolution"].should eq(sent)
    end
  end

  it "sends no resolution for audio" do
    input_for(InteractionsSpec.wav(resolution: :low)).first.as_h.has_key?("resolution").should be_false
  end

  it "rejects attachments the Decisions API has no part for" do
    archive = CrystalLLM::Attachment.new("https://example.com/files.zip", mime_type: "application/zip")

    expect_raises(CrystalLLM::UnsupportedAttachmentError, %r{application/zip}) { render(with: [archive]) }
  end

  it "leaves question limits and missing instructions to the API" do
    render(questions: %({"team": {"type": "choice", "criteria": {"only": null}}}))["questions"]["team"]["criteria"]
      .should eq(j(%({"only": ""})))
    render(questions: %({"urgent": {"type": "probability"}}))["questions"]["urgent"].should eq(j(%({"type": "noul"})))
  end

  it "prevents provider options from replacing model, input, or questions" do
    %w[model input questions].each do |key|
      expect_raises(ArgumentError, /#{key}/) { render(provider_options: %({"#{key}": {}})) }
    end
    render(provider_options: %({"extra": true}))["extra"].should eq(true)
  end

  it "matches reordered answers to declared question and option names" do
    response = CrystalLLM::Transport::Response.new(status: 200, body: j(BODY))

    judgment = protocol.parse_judgment_response(response, questions: JudgeSpec.questions(QUESTIONS))

    judgment.answers.keys.should eq(%w[urgent team severity])
    urgent = judgment["urgent"].as(CrystalLLM::Probability)
    urgent.probability.should eq(0.9)
    urgent.responds_to?(:confidence).should be_false
    team = judgment["team"].as(CrystalLLM::Choice)
    team.choice.should eq("Billing & payments")
    team.probabilities.should eq({"Billing & payments" => 0.9, "other" => 0.1})
    team.confidence.should eq(0.9)
    severity = judgment["severity"].as(CrystalLLM::Score)
    severity.score.should eq(0.2)
    severity.levels.should eq(j(%(["Minor", "Major"])).as_a)
    severity.probabilities.should eq({0 => 0.8, 1 => 0.2})
    severity.confidence.should eq(0.8)
    judgment.model.should eq(MODEL)
    judgment.raw.as(CrystalLLM::Transport::Response).should be(response)
    judgment.tokens.to_h.should eq(j(%({"input_tokens": 120, "output_tokens": 0})).as_h)
  end

  it "preserves structured score levels through the request and response" do
    questions = %({"severity": {"type": "score", "criteria": ["Minor", {"impact": "Outage"}, ["Major", "Blocking"]]}})

    render(questions: questions)["questions"]["severity"]["criteria"].should eq(
      j(%(["Minor", "{\\"impact\\":\\"Outage\\"}", "[\\"Major\\",\\"Blocking\\"]"])))

    answer = j(%({"answers": {"severity": {
      "type": "score", "score": 0.5, "confidence": 0.8,
      "legend": {"2": "[\\"Major\\",\\"Blocking\\"]", "0": "Minor", "1": "{\\"impact\\":\\"Outage\\"}"},
      "probabilities": {"2": 0.1, "0": 0.6, "1": 0.3}}}}))
    result = parse(answer, questions)["severity"].as(CrystalLLM::Score)

    result.levels.should eq(j(%(["Minor", {"impact": "Outage"}, ["Major", "Blocking"]])).as_a)
    result.score.should eq(0.5)
    result.probabilities.should eq({0 => 0.6, 1 => 0.3, 2 => 0.1})
    result.confidence.should eq(0.8)
  end

  it "preserves unknown input usage" do
    answers = JSON::Any.new(j(BODY).as_h.reject("usage"))

    parse(answers).tokens.to_h.should eq(j(%({"output_tokens": 0})).as_h)
  end

  it "normalizes malformed responses and answers that cannot map to their questions" do
    invalid = [
      JSON::Any.new(j(BODY).as_h.reject("answers")),
      body(&.delete("urgent")),
      body { |answers| answers["urgent"] = j(%({"type": "choice", "choice": "other"})) },
      body { |answers| answers["team"].as_h["choice"] = JSON::Any.new("unknown") },
      body { |answers| answers["team"]["probabilities"].as_h.delete("other") },
      body { |answers| answers["severity"]["probabilities"].as_h.delete("0") },
      body { |answers| answers["severity"].as_h["score"] = JSON::Any.new("high") },
      JSON::Any.new(j(BODY).as_h.merge({"answers" => j("[]")})),
      JSON::Any.new("not JSON"),
    ]

    invalid.each do |invalid_body|
      response = CrystalLLM::Transport::Response.new(status: 200, body: invalid_body)
      error = expect_raises(CrystalLLM::Error, /Gemini Decisions returned an invalid judgment/) do
        protocol.parse_judgment_response(response, questions: JudgeSpec.questions(QUESTIONS))
      end
      error.response.should be(response)
    end
  end
end
