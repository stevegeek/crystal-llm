# ported from spec/ruby_llm/providers/typesafe_spec.rb @ ruby_llm 2.3.0
#
# The examples that need the TypeSafe API itself (the `:live` context) are
# covered by the offline ones here and in spec/protocols/system_one_spec.cr.
require "../spec_helper"
require "../support/compatible_providers"
require "../support/fake_operations"
require "../support/judge_helpers"

private MODEL = "jev-latest"

private QUESTIONS = %({"urgent": {"type": "probability", "instructions": "Does this need attention today?"}})

private def answered(model : String, input : Int32, output : Int32) : FakeLLM::Reply
  FakeLLM.json({model: model, answers: {urgent: {type: "noul", noul: 0.9}},
                usage: {input_tokens: input, output_tokens: output}})
end

private def configure(base : String) : Nil
  CrystalLLM::Provider.register(:typesafe, CrystalLLM::Providers::TypeSafe)
  CompatSpec.configure do |config|
    config.typesafe_api_base = base
    config.typesafe_api_key = "local"
  end
end

describe CrystalLLM::Providers::TypeSafe do
  it "registers its configuration and authenticates with a bearer token" do
    CrystalLLM::Provider.register(:typesafe, CrystalLLM::Providers::TypeSafe)
    provider = CrystalLLM::Providers::TypeSafe.new(CompatSpec.config do |config|
      config.typesafe_api_key = "test-key"
      config.typesafe_api_base = "https://typesafe.example/v1-proxy"
    end)

    CrystalLLM::Provider.resolve(:typesafe).should eq(CrystalLLM::Providers::TypeSafe)
    CrystalLLM::Providers::TypeSafe.slug.should eq("typesafe")
    CrystalLLM::Providers::TypeSafe.protocols.keys.should eq(%w[system_one])
    CrystalLLM::Providers::TypeSafe.configuration_options.should eq(%w[typesafe_api_key typesafe_api_base])
    CrystalLLM::Providers::TypeSafe.configuration_requirements.should eq(%w[typesafe_api_key])
    provider.api_base.should eq("https://typesafe.example/v1-proxy")
    provider.headers.should eq({"Authorization" => "Bearer test-key"})
  end

  it "defaults to the hosted API and rejects a base that names the endpoint" do
    CrystalLLM::Providers::TypeSafe.new(CompatSpec.config(&.typesafe_api_key=("test"))).api_base
      .should eq("https://api.typesafe.ai")
    expect_raises(CrystalLLM::ConfigurationError, /typesafe_api_base should look like .*without \/v1\/systemone/) do
      CrystalLLM::Providers::TypeSafe.new(CompatSpec.config do |config|
        config.typesafe_api_key = "test"
        config.typesafe_api_base = "https://api.typesafe.ai/v1/systemone"
      end)
    end
  end

  it "uses the bundled catalog without requiring an explicit provider" do
    CrystalLLM::Provider.register(:typesafe, CrystalLLM::Providers::TypeSafe)
    model = CrystalLLM.models.find(MODEL)

    model.provider.should eq("typesafe")
    model.type.should eq("judgment")
    model.supports?(:judgment).should be_true
    CrystalLLM.models.chat_models.map(&.id).should_not contain(MODEL)
  end

  it "judges an unlisted local model without changing the hosted configuration" do
    CompatSpec.with_server(answered("english", 40, 0)) do |base, requests|
      CrystalLLM::Provider.register(:typesafe, CrystalLLM::Providers::TypeSafe)
      CompatSpec.configure { |config| config.typesafe_api_key = "hosted" }
      context = CrystalLLM.context do |config|
        config.typesafe_api_base = base
        config.typesafe_api_key = "local"
        config.default_judgment_model = "english"
      end

      result = context.judge("Please help today.", provider: :typesafe, assume_model_exists: true,
        questions: JSON.parse(QUESTIONS))

      result["urgent"].as(CrystalLLM::Probability).probability.should eq(0.9)
      result.model.should eq("english")
      result.tokens.input.should eq(40)
      result.tokens.output.should eq(0)
      result.cost.total.should be_nil
      requests.size.should eq(1)
      {requests.first.method, requests.first.resource}.should eq({"POST", "/v1/systemone"})
      requests.first.headers["Authorization"].should eq("Bearer local")
      CompatSpec.body(requests.first).should eq(JSON.parse(%({"model": "english", "state": "Please help today.",
        "questions": {"urgent": {"type": "noul", "instructions": "Does this need attention today?"}}})))
      CrystalLLM::Providers::TypeSafe.new(CrystalLLM.config).api_base.should eq("https://api.typesafe.ai")
    end
  end

  it "retries overloads, resolving dynamic input once and accounting for both attempts" do
    overloaded = FakeLLM.json({detail: "Overloaded"}, status: 529)
    CompatSpec.with_server(overloaded, answered(MODEL, 100, 10)) do |base, requests|
      configure(base)
      recorder = FakeOps.record
      calls = 0
      input = -> { calls += 1; "Please help today." }

      result = CrystalLLM.judge(input, model: MODEL, questions: JSON.parse(QUESTIONS))

      calls.should eq(1)
      requests.size.should eq(2)
      result.crystal_llm_usage_entries.map(&.status).should eq(%w[failed succeeded])
      result.tokens.input.should eq(100)
      result.cost.total.should be_nil
      FakeOps.usage(recorder).size.should eq(2)
    end
  end

  it "reports normalized errors through the shared transport" do
    CompatSpec.with_server(FakeLLM.json({detail: "Invalid API key"}, status: 401)) do |base, _|
      configure(base)

      expect_raises(CrystalLLM::UnauthorizedError, "Invalid API key") do
        CrystalLLM::Judgment.judge("Help", model: MODEL, questions: JudgeSpec.questions(QUESTIONS))
      end
    end
  end

  it "reports the message of a refusal rather than its JSON envelope" do
    refusal = FakeLLM.json({detail: {message: "Your organization has no available TypeSafe API credits"}},
      status: 402)
    CompatSpec.with_server(refusal) do |base, _|
      configure(base)

      expect_raises(CrystalLLM::PaymentRequiredError, "Your organization has no available TypeSafe API credits") do
        CrystalLLM::Judgment.judge("Help", model: MODEL, questions: JudgeSpec.questions(QUESTIONS))
      end
    end
  end

  it "lists the available judgment models" do
    catalog = FakeLLM.json({models: [{name: MODEL, description: "System One model",
                                      release_date: "2026-09-10T18:38:01Z"}]})
    CompatSpec.with_server(catalog) do |base, requests|
      configure(base)

      models = CrystalLLM::Providers::TypeSafe.new(CrystalLLM.config).list_models

      requests.first.resource.should eq("/v1/models")
      models.map(&.id).should eq([MODEL])
      models.map(&.type).uniq.should eq(["judgment"])
    end
  end

  it "does not speak chat" do
    provider = CrystalLLM::Providers::TypeSafe.new(CompatSpec.config(&.typesafe_api_key=("test")))

    expect_raises(CrystalLLM::Error, "TypeSafe doesn't support chat") do
      provider.complete([CompatSpec.user("Hi")], tools: CompatSpec.tools, temperature: nil,
        model: CompatSpec.model(MODEL, "typesafe"))
    end
  end
end
