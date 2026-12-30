# ported from spec/ruby_llm/providers/gemini_judgments_spec.rb @ ruby_llm 2.3.0.
# The requests ruby_llm stubs are answered by a local server the Gemini
# provider is pointed at. A question is its definition until `Judge` is
# ported, so the judgments go through `Judgment.judge`.

require "../protocols/interactions_helper"
require "../support/judge_helpers"

private def j(text : String) : JSON::Any
  InteractionsSpec.json(text)
end

private MODEL     = InteractionsSpec::JUDGMENT_MODEL
private QUESTIONS = %({"urgent": {"type": "probability", "instructions": "Does this need attention today?"}})

# Points the Gemini provider at the server at *base*.
private def configure(base : String) : Nil
  CrystalLLM::Provider.register :gemini, CrystalLLM::Providers::Gemini
  config = CrystalLLM.config
  config.gemini_api_key = "test-key"
  config.gemini_api_base = base
  config.max_retries = 0
end

private def judge(input : String) : CrystalLLM::Judgment
  CrystalLLM::Judgment.judge(input, model: MODEL, provider: :gemini, questions: JudgeSpec.questions(QUESTIONS))
end

private def error_body(code : String, message : String) : String
  {error: {code: code, message: message}}.to_json
end

describe CrystalLLM::Providers::Gemini do
  it "routes judgments to Decisions, whatever the model" do
    configure("http://127.0.0.1:9/v1beta")
    provider = CrystalLLM::Providers::Gemini.new(CrystalLLM.config)
    request = CrystalLLM::Provider::Request.new(operation: "judge")

    provider.protocol_for(InteractionsSpec.model(MODEL), request).should eq(CrystalLLM::Protocols::Gemini::Decisions)
    provider.protocol_for(nil, request).should eq(CrystalLLM::Protocols::Gemini::Decisions)
  end

  it "routes judgments through the Gemini connection and accounts for input usage" do
    answer = %({"answers": {"urgent": {"type": "noul", "noul": 0.9, "confidence": 0.9}},
                "usage": {"total_input_tokens": 40}})
    InteractionsSpec.with_server(answer) do |base, requests|
      configure(base)

      result = judge("Help today.")

      requests.map { |request| {request.method, request.resource} }.should eq([{"POST", "/v1beta/decisions"}])
      requests.first.headers["x-goog-api-key"].should eq("test-key")
      j(requests.first.body).should eq(j(%({"model": "models/#{MODEL}", "input": "Help today.",
        "questions": {"urgent": {"type": "noul", "instructions": "Does this need attention today?"}}})))
      result["urgent"].as(CrystalLLM::Probability).probability.should eq(0.9)
      result.model.should eq(MODEL)
      result.tokens.to_h.should eq(j(%({"input_tokens": 40, "output_tokens": 0})).as_h)
      registry_model = CrystalLLM.models.find(MODEL, provider: :gemini)
      result.cost.total.should eq(CrystalLLM::Cost.new(tokens: result.tokens, model: registry_model).total)
      result.crystal_llm_usage_entries.map(&.operation).should eq(["judgment"])
    end
  end

  it "preserves the configured base URL and normalizes HTTP errors" do
    InteractionsSpec.with_server(%({"error": {"message": "Invalid API key"}}), status: 401) do |base, requests|
      configure(base)

      expect_raises(CrystalLLM::UnauthorizedError, "Invalid API key") { judge("Help") }
      requests.map(&.resource).should eq(["/v1beta/decisions"])
    end
  end

  it "normalizes HTTP 400 safety blocks without losing error details" do
    %w[safety prohibited_content blocklist image_safety content_blocked].each do |code|
      InteractionsSpec.with_server(error_body(code, "Blocked private input"), status: 400) do |base, requests|
        configure(base)
        CrystalLLM.config.redact_error_messages = true

        error = expect_raises(CrystalLLM::ContentFilterError) { judge(code) }

        error.response.not_nil!.status.should eq(400)
        error.provider.should eq("gemini")
        error.error_code.should eq(code)
        error.provider_message.should eq("Blocked private input")
        error.message.not_nil!.should_not contain("Blocked private input")
        requests.size.should eq(1)
        j(requests.first.body)["input"].should eq(code)
      end
    end
  end

  it "keeps other HTTP 400 errors as bad requests" do
    InteractionsSpec.with_server(error_body("invalid_argument", "Too many questions"), status: 400) do |base, _requests|
      configure(base)

      error = expect_raises(CrystalLLM::BadRequestError, "Too many questions") { judge("Help") }
      error.should_not be_a(CrystalLLM::ContentFilterError)
    end
  end

  it "records billed usage when the answers cannot be parsed" do
    InteractionsSpec.with_server(%({"answers": {}, "usage": {"total_input_tokens": 80}})) do |base, _requests|
      configure(base)
      instrumenter = CaptureInstrumenter.new
      CrystalLLM.config.instrumenter = instrumenter

      expect_raises(CrystalLLM::Error, /invalid judgment/) { judge("Help") }

      usage = instrumenter.events.select { |(name, _)| name == "usage.crystal_llm" }.map(&.last)
      usage.size.should eq(1)
      usage.first["operation"].should eq("judgment")
      usage.first["status"].should eq("failed")
      usage.first["tokens"].as(CrystalLLM::Tokens).to_h.should eq(j(%({"input_tokens": 80, "output_tokens": 0})).as_h)
    end
  end

  # ruby_llm runs these against the Decisions API; here the server answers
  # with the responses it recorded, and each request is checked against the
  # one it recorded.
  describe "with the Decisions API" do
    it "judges all three question types through the compact DSL" do
      answer = %({"answers": {
        "urgent": {"confidence": 0.9311117607727707, "noul": 0.9311117607727707, "type": "noul"},
        "department": {"confidence": 0.993829741456098, "choice": "billing", "type": "choice",
                       "probabilities": {"billing": 0.993829741456098, "other": 0.001460820446409161,
                                         "technical": 0.004709438097492867}},
        "frustration": {"confidence": 0.6269692521755009, "score": 0.9016957543917034, "type": "score",
                        "probabilities": {"0": 0.23566749671639786, "1": 0.6269692521755009, "2": 0.13736325110810121},
                        "legend": {"1": "Expresses frustration", "0": "Calm and polite", "2": "Angry or hostile"}}},
        "usage": {"total_tokens": 252, "total_input_tokens": 252,
                  "input_tokens_by_modality": [{"modality": "text", "tokens": 252}], "total_output_tokens": 0}})
      # What the Judge DSL of ruby_llm's example declares.
      questions = j(%({
        "urgent": {"type": "probability", "instructions": "Does the customer explicitly need action today?",
                   "criteria": {"yes": "Explicitly asks for action today", "no": "No deadline or a later deadline"}},
        "department": {"type": "choice", "instructions": "Which team should handle this message?",
                       "criteria": {"billing": "Payments and refunds", "technical": "Bugs and integrations",
                                    "other": null}},
        "frustration": {"type": "score", "instructions": "How frustrated is the customer?",
                        "criteria": ["Calm and polite", "Expresses frustration", "Angry or hostile"]}
      }))
      InteractionsSpec.with_server(answer) do |base, requests|
        configure(base)
        message = j(%({"message": "I was charged twice. Please refund the duplicate charge today."}))

        result = CrystalLLM::Judgment.judge(message, model: MODEL, provider: :gemini, questions: JudgeSpec.questions(questions))

        result["urgent"].as(CrystalLLM::Probability).probability.should be_close(0.5, 0.49)
        department = result["department"].as(CrystalLLM::Choice)
        %w[billing technical other].should contain(department.choice)
        department.probabilities.keys.should eq(%w[billing technical other])
        frustration = result["frustration"].as(CrystalLLM::Score)
        frustration.score.should be_close(1.0, 1.0)
        frustration.probabilities.keys.should eq([0, 1, 2])
        result.tokens.input.not_nil!.should be > 0
        result.tokens.output.should eq(0)
        result.model.should eq(MODEL)
        j(requests.first.body).should eq(j(%({"model": "models/#{MODEL}",
          "input": "{\\"message\\":\\"I was charged twice. Please refund the duplicate charge today.\\"}",
          "questions": {
            "urgent": {"type": "noul", "instructions": "Does the customer explicitly need action today?",
                       "criteria": {"true_description": "Explicitly asks for action today",
                                    "false_description": "No deadline or a later deadline"}},
            "department": {"type": "choice", "instructions": "Which team should handle this message?",
                           "criteria": {"billing": "Payments and refunds", "technical": "Bugs and integrations",
                                        "other": ""}},
            "frustration": {"type": "score", "instructions": "How frustrated is the customer?",
                            "criteria": ["Calm and polite", "Expresses frustration", "Angry or hostile"]}}})))
      end
    end

    it "judges an image without text input" do
      answer = %({"answers": {
        "complexity": {"confidence": 0.43670304491512385, "score": 0.7031370432015258, "type": "score",
                       "probabilities": {"1": 0.4234568669682265, "0": 0.43670304491512385, "2": 0.13984008811664966},
                       "legend": {"0": "Simple shape", "2": "Detailed scene", "1": "Several shapes"}},
        "logo": {"confidence": 0.800247501160216, "noul": 0.800247501160216, "type": "noul"},
        "color": {"confidence": 0.9990175004666916, "choice": "red", "type": "choice",
                  "probabilities": {"red": 0.9990175004666916, "green": 0.0004778916605065237,
                                    "blue": 0.0005046078728018277}}},
        "usage": {"total_tokens": 1281, "total_input_tokens": 1281, "total_output_tokens": 0}})
      questions = j(%({
        "logo": {"type": "probability", "instructions": "Is this image a logo?"},
        "color": {"type": "choice", "instructions": "What is the dominant color?",
                  "options": {"red": null, "blue": null, "green": null}},
        "complexity": {"type": "score", "instructions": "How complex is this image?",
                       "levels": ["Simple shape", "Several shapes", "Detailed scene"]}
      }))
      image = Path[InteractionsSpec::FIXTURES, "ruby.png"]
      InteractionsSpec.with_server(answer) do |base, requests|
        configure(base)

        result = CrystalLLM::Judgment.judge(nil, with: image, model: MODEL, provider: :gemini, questions: JudgeSpec.questions(questions))

        result["logo"].as(CrystalLLM::Probability).probability.should be_close(0.5, 0.49)
        %w[red blue green].should contain(result["color"].as(CrystalLLM::Choice).choice)
        result["complexity"].as(CrystalLLM::Score).score.should be_close(1.0, 1.0)
        result.tokens.input.not_nil!.should be > 0
        j(requests.first.body).should eq(j({
          model:     "models/#{MODEL}",
          input:     [{type: "image", mime_type: "image/png", data: Base64.strict_encode(File.read(image))}],
          questions: {
            logo:  {type: "noul", instructions: "Is this image a logo?"},
            color: {type: "choice", instructions: "What is the dominant color?",
                    criteria: {red: "", blue: "", green: ""}},
            complexity: {type: "score", instructions: "How complex is this image?",
                         criteria: ["Simple shape", "Several shapes", "Detailed scene"]},
          },
        }.to_json))
      end
    end

    it "judges audio, video, and a PDF" do
      questions = j(%({"ruby": {"type": "probability",
                                "instructions": "Is this about the Ruby programming language?"}}))
      answers = [
        %({"answers": {"ruby": {"confidence": 0.9434435650038397, "noul": 0.9434435650038397, "type": "noul"}},
           "usage": {"total_tokens": 211, "total_input_tokens": 211, "total_output_tokens": 0}}),
        %({"answers": {"ruby": {"confidence": 0.8595521146684357, "noul": 0.14044788533156422, "type": "noul"}},
           "usage": {"total_tokens": 1039, "total_input_tokens": 1039, "total_output_tokens": 0}}),
        %({"answers": {"ruby": {"confidence": 0.9545939128563501, "noul": 0.04540608714364987, "type": "noul"}},
           "usage": {"total_tokens": 1419, "total_input_tokens": 1419, "total_output_tokens": 0}}),
      ]
      files = [InteractionsSpec.wav, InteractionsSpec.mp4,
               CrystalLLM::Attachment.new(Path[InteractionsSpec::FIXTURES, "sample.pdf"])]
      InteractionsSpec.with_server(answers) do |base, requests|
        configure(base)

        files.each do |file|
          result = CrystalLLM::Judgment.judge(nil, with: file, model: MODEL, provider: :gemini, questions: JudgeSpec.questions(questions))

          result["ruby"].as(CrystalLLM::Probability).probability.should be_close(0.5, 0.5)
          result.tokens.input.not_nil!.should be > 0
        end
        requests.map { |request| j(request.body)["input"].as_a.map { |part| part.as_h.reject("data") } }.should eq(
          [%w[audio audio/wav], %w[video video/mp4], %w[document application/pdf]].map do |(type, mime_type)|
            [{"type" => JSON::Any.new(type), "mime_type" => JSON::Any.new(mime_type)}]
          end)
        requests.map { |request| j(request.body)["input"][0]["data"] }.should eq(files.map { |file| file.encoded })
      end
    end
  end
end
