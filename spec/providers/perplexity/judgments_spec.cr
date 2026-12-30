# ported from spec/ruby_llm/providers/perplexity/judgments_spec.rb @ ruby_llm 2.3.0
#
# The live examples answer from a local server with the responses upstream
# recorded for them (see `RecordedChat`).
require "../perplexity_helper"
require "../../support/judge_helpers"
require "../../support/recorded_chat"

private MODEL = "pplx-decider-latest"

private DOCUMENTED = %({
  "model": "pplx-decider-latest",
  "answers": {
    "defect": {"type": "noul", "noul": 0.9424522889347015},
    "sentiment": {"type": "choice", "choice": "mixed", "confidence": 0.9255246944002182,
      "probabilities": {"positive": 0.020649883775315993, "mixed": 0.9503497962668123, "negative": 0.02900031995787183}},
    "severity": {"type": "score", "score": 1.7838686319784252, "confidence": 0.7838686319784252,
      "legend": {"0": "Cosmetic", "1": "Inconvenient", "2": "Product unusable"},
      "probabilities": {"0": 0.008423954913615923, "1": 0.199283458194343, "2": 0.7922925868920411}}
  },
  "usage": {"input_tokens": 367, "output_tokens": 3}
})

private QUESTIONS = %({
  "defect": {"type": "probability", "instructions": "Does the review report a product defect?"},
  "sentiment": {"type": "choice", "instructions": "What is the overall sentiment of the review?",
    "options": {"positive": "Mostly satisfied", "mixed": "Praise and complaints", "negative": "Mostly dissatisfied"}},
  "severity": {"type": "score", "instructions": "How severe is the reported problem?",
    "levels": ["Cosmetic", "Inconvenient", "Product unusable"]}
})

private DEFECT = %({"defect": {"type": "probability", "instructions": "Defect?"}})

private def render(input : JSON::Any | String | Nil, *,
                   with attachments : Array(CrystalLLM::Attachment) = [] of CrystalLLM::Attachment,
                   provider_options : String = "{}") : JSON::Any
  protocol = CrystalLLM::Providers::Perplexity::Decisions.new(PerplexitySpec.provider,
    CompatSpec.model(MODEL, "perplexity"))
  JSON::Any.new(protocol.render_judgment_payload(input, questions: JudgeSpec.questions(DEFECT), model: MODEL,
    with: attachments, provider_options: json_hash(provider_options)))
end

private def judge(base : String, input : String?, questions : String, protocol : String? = nil,
                  **options) : CrystalLLM::Judgment
  config = PerplexitySpec.config(base)
  config.perplexity_protocol = protocol
  CrystalLLM::Providers::Perplexity.new(config).judge(input, **options, questions: JudgeSpec.questions(questions),
    model: CompatSpec.model(MODEL, "perplexity"))
end

private class PerplexityTriage < CrystalLLM::Judge
  model "pplx-decider-latest", provider: :perplexity, assume_model_exists: true
  probability :urgent, "Does the customer explicitly need action today?" do
    yes "Explicitly asks for action today"
    no "No deadline or a later deadline"
  end
  choice :department, "Which team should handle this message?" do
    billing "Payments and refunds"
    technical "Bugs and integrations"
    other nil
  end
  score :frustration, "How frustrated is the customer?",
    ["Calm and polite", "Expresses frustration", "Angry or hostile"]
end

describe CrystalLLM::Providers::Perplexity::Judgments do
  it "routes judgments through Decisions and chats through the Agent API" do
    CompatSpec.with_server(FakeLLM.json(JSON.parse(DOCUMENTED)), FakeLLM.json({id: "r", status: "completed",
                                                                               output: [] of String})) do |base, requests|
      judge(base, "Broken", QUESTIONS)
      PerplexitySpec.provider(base).complete([PerplexitySpec.user("Hi")], tools: CompatSpec.tools, temperature: nil,
        model: PerplexitySpec.model)

      requests.map(&.resource).should eq(%w[/v1/decisions /v1/agent])
    end
    CrystalLLM::Providers::Perplexity.protocols["decisions"].should eq(CrystalLLM::Providers::Perplexity::Decisions)
  end

  it "answers all three question types from the documented Decisions response" do
    input = "The headphones sound great, but the battery stopped charging after two weeks."
    CompatSpec.with_server(FakeLLM.json(JSON.parse(DOCUMENTED))) do |base, requests|
      result = judge(base, input, QUESTIONS)

      requests.size.should eq(1)
      requests.first.headers["Authorization"].should eq("Bearer test")
      CompatSpec.body(requests.first).should eq(JSON.parse({model: MODEL, state: input, questions: {
        defect:    {type: "noul", instructions: "Does the review report a product defect?"},
        sentiment: {type: "choice", instructions: "What is the overall sentiment of the review?",
                    criteria: {positive: "Mostly satisfied", mixed: "Praise and complaints",
                               negative: "Mostly dissatisfied"}},
        severity: {type: "score", instructions: "How severe is the reported problem?",
                   criteria: ["Cosmetic", "Inconvenient", "Product unusable"]},
      }}.to_json))
      result["defect"].as(CrystalLLM::Probability).probability.should eq(0.9424522889347015)
      sentiment = result["sentiment"].as(CrystalLLM::Choice)
      sentiment.choice.should eq("mixed")
      sentiment.probabilities.keys.should eq(%w[positive mixed negative])
      severity = result["severity"].as(CrystalLLM::Score)
      severity.score.should eq(1.7838686319784252)
      severity.levels.should eq(["Cosmetic", "Inconvenient", "Product unusable"])
      severity.probabilities[2].should eq(0.7922925868920411)
      result.model.should eq(MODEL)
      {result.tokens.input, result.tokens.output}.should eq({367, 3})
    end
  end

  it "judges through Decisions even when chat uses a configured protocol" do
    answer = FakeLLM.json({model: MODEL, answers: {defect: {type: "noul", noul: 0.94}},
                           usage: {input_tokens: 40, output_tokens: 1}})
    CompatSpec.with_server(answer) do |base, requests|
      result = judge(base, "Broken after a week", DEFECT, protocol: "chat_completions")

      result["defect"].as(CrystalLLM::Probability).probability.should eq(0.94)
      requests.map(&.resource).should eq(%w[/v1/decisions])
    end
  end

  it "puts images in the state as data URL parts" do
    image = CompatSpec.image
    part = {type: "image_url", image_url: {url: image.for_llm}}

    image.for_llm.should start_with("data:image/png;base64,")
    render("Which color is the square?", with: [image])["state"]
      .should eq(JSON.parse(["Which color is the square?", part].to_json))
    render(nil, with: [image])["state"].should eq(JSON.parse([part].to_json))
    render(JSON.parse(%({"title": "Logo"})), with: [image])["state"]
      .should eq(JSON.parse([{title: "Logo"}, part].to_json))
    render("Help")["state"].should eq("Help")
    render("Help", provider_options: %({"mode": "web_grounding"}))["mode"].should eq("web_grounding")
  end

  it "inlines remote images, which Decisions accepts only as data URLs" do
    CompatSpec.with_server(FakeLLM::Reply.new(body: "png bytes", content_type: "image/png")) do |base, _requests|
      state = render("Look", with: [CrystalLLM::Attachment.new("#{base}/ruby.png")])["state"]

      state.should eq(JSON.parse(["Look", {type: "image_url", image_url: {
        url: "data:image/png;base64,#{Base64.strict_encode("png bytes")}",
      }}].to_json))
    end
  end

  it "rejects attachments other than images, and uploaded files" do
    pdf = CrystalLLM::Attachment.new(Path[CompatSpec::FIXTURES, "sample.pdf"])
    uploaded = CrystalLLM::Attachment.new(
      CrystalLLM::UploadedFile.new(id: "file-123", filename: "receipt.png", mime_type: "image/png"))

    expect_raises(CrystalLLM::UnsupportedAttachmentError, /application\/pdf/) { render("Read", with: [pdf]) }
    expect_raises(CrystalLLM::UnsupportedAttachmentError, /image\/png/) { render("Read", with: [uploaded]) }
  end

  it "reports normalized Perplexity errors" do
    reply = FakeLLM.json({error: {message: "Invalid model 'pplx-decidr-latest'.", type: "invalid_request_error",
                                  param: nil, code: nil}}, status: 400)
    CompatSpec.with_server(reply) do |base, _requests|
      expect_raises(CrystalLLM::BadRequestError, "Invalid model 'pplx-decidr-latest'.") { judge(base, "Help", DEFECT) }
    end
  end

  describe "with the Decisions API" do
    it "judges all three question types through the compact DSL" do
      RecordedChat.with_provider("perplexity",
        "providers_perplexity_judgments_with_the_decisions_api_judges_all_three_question_types_through_the_compact_dsl") do
        result = PerplexityTriage.judge("I was charged twice. Please refund the duplicate charge today.")

        (0..1).covers?(result["urgent"].as(CrystalLLM::Probability).probability).should be_true
        department = result["department"].as(CrystalLLM::Choice)
        %w[billing technical other].should contain(department.choice)
        department.probabilities.keys.sort!.should eq(%w[billing other technical])
        frustration = result["frustration"].as(CrystalLLM::Score)
        (0..2).covers?(frustration.score).should be_true
        frustration.probabilities.keys.should eq([0, 1, 2])
        result.tokens.input.not_nil!.should be > 0
        result.model.should eq(MODEL)
      end
    end

    it "judges an image without text input" do
      RecordedChat.with_provider("perplexity",
        "providers_perplexity_judgments_with_the_decisions_api_judges_an_image_without_text_input") do
        result = CrystalLLM.judge(with: CompatSpec.image, model: MODEL, provider: :perplexity, assume_model_exists: true,
          questions: {
            logo:  {type: :probability, instructions: "Is this image a logo?"},
            color: {type: :choice, instructions: "What is the dominant color?",
                    options: {red: nil, blue: nil, green: nil}},
          })

        (0..1).covers?(result["logo"].as(CrystalLLM::Probability).probability).should be_true
        %w[red blue green].should contain(result["color"].as(CrystalLLM::Choice).choice)
        result.tokens.input.not_nil!.should be > 0
      end
    end
  end
end
