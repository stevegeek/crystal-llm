# ported from spec/ruby_llm/judge_spec.rb @ ruby_llm 2.2.3
#
# Not ported: "rejects missing or unknown runtime inputs", which do not
# compile here (`JudgeSpecInputs.new` without `ticket:`, or with `extra:`).
require "./spec_helper"
require "./support/compatible_providers"
require "./support/fake_operations"
require "file_utils"

private MODEL = "jev-latest"

private URGENT = {model: MODEL, answers: {urgent: {type: "noul", noul: 0.9}},
                  usage: {input_tokens: 100, output_tokens: 10}}

class JudgeSpecTriage < CrystalLLM::Judge
  model MODEL, provider: :typesafe, assume_model_exists: true
  probability :urgent, "Does this need attention today?"
end

class JudgeSpecChild < JudgeSpecTriage
  probability :urgent, "Does this require an immediate response?"
end

JUDGE_SPEC_CALLS = [] of String

class JudgeSpecResolved < CrystalLLM::Judge
  inputs :ticket
  model -> {
    JUDGE_SPEC_CALLS << "model"
    MODEL
  }, provider: :typesafe, assume_model_exists: true
  probability :urgent, -> {
    JUDGE_SPEC_CALLS << "question"
    {question: "Is this urgent?", deadline: ticket}
  } do
    yes -> {
      JUDGE_SPEC_CALLS << "criteria"
      "Due #{ticket}"
    }
    no "No deadline"
  end
end

class JudgeSpecTyped < CrystalLLM::Judge
  inputs teams : Array(String), tier : String
  model provider: :typesafe, assume_model_exists: true do
    tier == "pro" ? MODEL : "jev-preview"
  end
  choice :team, "Which team should handle this?", -> { teams.to_h { |team| {team, "The #{team} team"} } }
end

JUDGE_SPEC_DESCRIPTIONS = {"yes" => "Today", "no" => "Later"}

class JudgeSpecIsolated < JudgeSpecTriage
  probability :urgent, "Is it urgent?", JUDGE_SPEC_DESCRIPTIONS
end

class JudgeSpecDefault < CrystalLLM::Judge
  probability :urgent, "Does this need attention today?"
end

class JudgeSpecDefaultChild < JudgeSpecDefault
end

class JudgeSpecOverridden < CrystalLLM::Judge
  probability :urgent, "Does this need attention today?"
end

class JudgeSpecKernelNames < JudgeSpecTriage
end

class JudgeSpecAllTypes < JudgeSpecTriage
  choice(:department, ["Which team?", "Pick one"]) do
    billing do
      handles %w[Charges Refunds]
      excludes "Account access"
    end
    other nil
  end
  score(:frustration, "How frustrated?") { [{description: "Calm"}, %w[Angry Hostile]] }
end

class JudgeSpecOptions < JudgeSpecTriage
  provider_options extension: {enabled: true}
end

class JudgeSpecDeferredOptions < JudgeSpecTriage
  inputs :flag
  provider_options do
    extension do
      enabled flag
    end
  end
end

JudgeSpecAllTypesBody = {
  model:   MODEL,
  answers: {
    urgent:      {type: "noul", noul: 0.9},
    department:  {type: "choice", choice: "billing", probabilities: {billing: 0.9, other: 0.1}, confidence: 0.8},
    frustration: {type: "score", score: 0.25, confidence: 0.5, probabilities: {"0": 0.75, "1": 0.25},
                  legend: {"0": {description: "Calm"}, "1": %w[Angry Hostile]}},
  },
  usage: {input_tokens: 200, output_tokens: 30},
}

class JudgeSpecReaders < JudgeSpecTriage
  score "model", "Which model?", %w[Small Large]
  choice "needs review", "Review?", {yes: "Yes", no: "No"}
end

class JudgeSpecRedeclared < JudgeSpecTriage
  choice :urgent, "How urgent?", {now: "Now", later: "Later"}
end

private def configure(base : String) : Nil
  CrystalLLM::Provider.register(:typesafe, CrystalLLM::Providers::TypeSafe)
  CompatSpec.configure do |config|
    config.typesafe_api_base = base
    config.typesafe_api_key = "local"
  end
end

# Runs the block against a TypeSafe server answering every request with
# *body*, yielding the JSON body of each request it received.
private def with_typesafe(body = URGENT, &)
  CompatSpec.with_server(FakeLLM.json(body)) do |base, requests|
    configure(base)
    yield -> { requests.map { |request| JSON.parse(request.body) } }, requests
  end
end

private def events(recorder : FakeOps::Recorder, name : String) : Array(CrystalLLM::Support::Instrumentation::Payload)
  recorder.named(name).map(&.payload)
end

describe CrystalLLM::Judge do
  it "judges plain text and returns a typed probability with accounting" do
    with_typesafe do |bodies|
      result = JudgeSpecTriage.judge("Please help today.")

      bodies.call.first.should eq(JSON.parse({
        model: MODEL, state: "Please help today.",
        questions: {urgent: {type: "noul", instructions: "Does this need attention today?"}},
      }.to_json))
      result.should be_a(CrystalLLM::Judgment)
      result["urgent"].should be_a(CrystalLLM::Probability)
      result.urgent.as(CrystalLLM::Probability).probability.should eq(0.9)
      result.tokens.input.should eq(100)
      result.tokens.output.should eq(10)
      result.cost.total.should be_nil
      result.crystal_llm_usage_entries.first.operation.should eq("judgment")
    end
  end

  it "builds nested input data with one request" do
    with_typesafe do |bodies|
      JudgeSpecTriage.judge do
        message "Please help today."
        customer do
          plan "Pro"
          previous_contacts 2
        end
      end

      bodies.call.size.should eq(1)
      bodies.call.first["state"].should eq(JSON.parse(
        %({"message": "Please help today.", "customer": {"plan": "Pro", "previous_contacts": 2}})))
    end
  end

  it "accepts arrays, hashes, procs, and blocks returning input" do
    with_typesafe do |bodies|
      values = [JSON::Any.new("Please help"), JSON.parse(%({"message": "Please help"})),
                JSON.parse(%(["First message", "Second message"]))]
      JudgeSpecTriage.judge("Please help")
      JudgeSpecTriage.judge(-> { "Please help" })
      JudgeSpecTriage.judge { "Please help" }
      JudgeSpecTriage.judge({message: "Please help"})
      JudgeSpecTriage.judge(-> { {message: "Please help"} })
      JudgeSpecTriage.judge { {message: "Please help"} }
      JudgeSpecTriage.judge(["First message", "Second message"])
      JudgeSpecTriage.judge(-> { ["First message", "Second message"] })
      JudgeSpecTriage.judge { ["First message", "Second message"] }

      bodies.call.map(&.["state"]).should eq(values.flat_map { |value| [value] * 3 })
    end
  end

  it "accepts an explicit block receiver" do
    with_typesafe do |bodies|
      JudgeSpecTriage.judge { |data| data.message "Please help today." }

      bodies.call.first["state"].should eq(JSON.parse(%({"message": "Please help today."})))
    end
  end

  it "declares fields named like top-level methods without calling them" do
    with_typesafe do |bodies|
      directory = File.tempname("crystal_llm-judge-spec")
      Dir.mkdir(directory)
      begin
        command = "touch #{File.join(directory, "ran")}"
        kind = "email"
        channel = "phone"
        JudgeSpecTriage.judge do
          system command
          format kind
          display "banner"
          puts "shown"
          customer { method channel }
        end

        Dir.children(directory).should be_empty
        bodies.call.first["state"].should eq(JSON.parse({
          system: command, format: kind, display: "banner", puts: "shown", customer: {method: channel},
        }.to_json))
      ensure
        FileUtils.rm_rf(directory)
      end
    end
  end

  it "keeps successive judgments independent" do
    with_typesafe do |bodies|
      judge = JudgeSpecTriage.new
      judge.judge("First")
      judge.judge("Second")

      bodies.call.map(&.["state"]).should eq([JSON::Any.new("First"), JSON::Any.new("Second")])
    end
  end

  it "resolves declared inputs and procs once per judgment, including nested values" do
    with_typesafe do |bodies|
      JUDGE_SPEC_CALLS.clear
      JudgeSpecResolved.judge(ticket: "today") { message "Please help #{ticket}" }

      JUDGE_SPEC_CALLS.sort.should eq(%w[criteria model question])
      bodies.call.first["state"].should eq(JSON.parse(%({"message": "Please help today"})))
      urgent = bodies.call.first["questions"]["urgent"]
      urgent["instructions"].should eq(JSON.parse(%({"question": "Is this urgent?", "deadline": "today"})))
      urgent["criteria"].should eq(JSON.parse(%({"true": "Due today", "false": "No deadline"})))
    end
  end

  it "takes typed inputs in model, question, and input blocks, and judges an instance built with them" do
    reply = {model: MODEL, answers: {team: {type: "choice", choice: "billing", confidence: 0.8,
                                            probabilities: {billing: 0.8, support: 0.2}}}}
    with_typesafe(reply) do |bodies|
      result = JudgeSpecTyped.judge("Refund please", teams: %w[billing support], tier: "pro")
      JudgeSpecTyped.new(teams: %w[billing], tier: "free").judge { message "For #{teams.first}" }

      result.team.as(CrystalLLM::Choice).choice.should eq("billing")
      bodies.call.map(&.["model"]).should eq([JSON::Any.new(MODEL), JSON::Any.new("jev-preview")])
      bodies.call.first["questions"]["team"]["criteria"].should eq(
        JSON.parse(%({"billing": "The billing team", "support": "The support team"})))
      bodies.call.last["state"].should eq(JSON.parse(%({"message": "For billing"})))
      JudgeSpecTyped.inputs.should eq(%w[teams tier])
      JudgeSpecResolved.inputs.should eq(%w[ticket])
      JudgeSpecTriage.inputs.should be_empty
    end
  end

  it "inherits configuration while allowing a subclass to replace a question" do
    with_typesafe do |bodies|
      JudgeSpecChild.judge("Help")
      JudgeSpecTriage.judge("Help")

      bodies.call.map(&.["questions"]["urgent"]["instructions"]).should eq([
        JSON::Any.new("Does this require an immediate response?"), JSON::Any.new("Does this need attention today?"),
      ])
      JudgeSpecChild.model.should eq(JudgeSpecTriage.model)
    end
  end

  it "isolates mutable question definitions from their original data" do
    with_typesafe do |bodies|
      JUDGE_SPEC_DESCRIPTIONS["yes"] = "Changed"

      JudgeSpecIsolated.judge("Help")

      bodies.call.first["questions"]["urgent"]["criteria"]["true"].should eq("Today")
    end
  end

  it "supports one-off questions through the top-level entry point" do
    with_typesafe do
      result = CrystalLLM.judge("Help", model: MODEL, provider: :typesafe, assume_model_exists: true,
        questions: {urgent: {type: :probability, instructions: "Is this urgent?"}})

      result["urgent"].as(CrystalLLM::Probability).probability.should eq(0.9)
    end
  end

  it "supports isolated contexts and forwards provider options and instrumentation metadata" do
    with_typesafe do |bodies, requests|
      recorder = FakeOps::Recorder.new
      context = CrystalLLM.context do |config|
        config.typesafe_api_key = "tenant-key"
        config.instrumenter = recorder
      end
      context.judge("Help", model: MODEL, provider: :typesafe, assume_model_exists: true,
        provider_options: {extension: {enabled: true}}, metadata: {ticket_id: 42},
        questions: {urgent: {type: :probability, instructions: "Is this urgent?"}})

      requests.size.should eq(1)
      requests.first.headers["Authorization"].should eq("Bearer tenant-key")
      bodies.call.first["extension"].should eq(JSON.parse(%({"enabled": true})))
      event = recorder.event("judgment.crystal_llm").payload
      event["metadata"].should eq({"ticket_id" => JSON::Any.new(42_i64)})
      event["question_count"].should eq(1)
      event["attachment_count"].should eq(0)
    end
  end

  it "takes provider options a class declares, as a Hash or a block" do
    with_typesafe do |bodies|
      JudgeSpecOptions.judge("Help")
      JudgeSpecDeferredOptions.judge("Help", flag: true)
      JudgeSpecOptions.judge("Help", provider_options: {extension: {enabled: false}})

      bodies.call.map(&.["extension"]["enabled"]).should eq([true, true, false].map { |value| JSON::Any.new(value) })
      JudgeSpecOptions.provider_options.should eq(JSON.parse(%({"extension": {"enabled": true}})))
    end
  end

  it "accepts images with or without input and rejects them on text-only protocols before sending" do
    with_typesafe do |bodies|
      image = "https://example.com/receipt.png"

      expect_raises(CrystalLLM::UnsupportedAttachmentError, /image\/png/) { JudgeSpecTriage.judge("Help", with: image) }
      expect_raises(CrystalLLM::UnsupportedAttachmentError) { JudgeSpecTriage.judge(with: [image]) }
      expect_raises(ArgumentError, /Judgment input/) { JudgeSpecTriage.judge(with: [] of String) }
      bodies.call.should be_empty
    end
  end

  it "rejects duplicate questions, including String and Symbol spellings" do
    expect_raises(ArgumentError, /Duplicate question/) { JudgeSpecTriage.probability "urgent", "Another question" }
    expect_raises(ArgumentError, /Duplicate question/) do
      JudgeSpecTriage.judge("Help", questions: {urgent: {type: :probability}})
    end
  end

  it "rejects conflicting input and block declarations before sending a request" do
    with_typesafe do |bodies|
      expect_raises(ArgumentError, /input or a block/) { JudgeSpecTriage.judge("Help") { "Other input" } }
      expect_raises(ArgumentError, /declare fields or return a value/) do
        JudgeSpecTriage.judge do
          message "Help"
          {another: "value"}
        end
      end
      bodies.call.should be_empty
    end
  end

  it "rejects duplicate data keys and non-JSON values without stringifying them" do
    with_typesafe do |bodies|
      expect_raises(ArgumentError, /Unsupported judgment data/) { JudgeSpecTriage.judge(Reference.new) }
      expect_raises(ArgumentError, /finite/) { JudgeSpecTriage.judge(Float64::NAN) }
      expect_raises(ArgumentError, /finite/) { JudgeSpecTriage.judge({message: Float64::INFINITY}) }
      expect_raises(ArgumentError, /Duplicate judgment key/) do
        JudgeSpecTriage.judge({:message => "A", "message" => "B"})
      end
      expect_raises(ArgumentError, /keys must be/) { JudgeSpecTriage.judge({1 => "A"}) }
      expect_raises(ArgumentError, /Duplicate judgment field/) do
        JudgeSpecTriage.judge do
          message "A"
          message "B"
        end
      end
      bodies.call.should be_empty
    end
  end

  it "requires questions and non-nil input" do
    expect_raises(ArgumentError, /at least one question/) { CrystalLLM::Judge.judge("Help") }
    expect_raises(ArgumentError, /Judgment input/) { JudgeSpecTriage.judge(nil) }
    expect_raises(ArgumentError, /Questions must be a Hash/) { JudgeSpecTriage.judge("Help", questions: ["urgent"]) }
  end

  describe "with a default judgment model" do
    it "uses the configured model without a model declaration" do
      with_typesafe do |bodies|
        CrystalLLM.config.default_judgment_model = MODEL

        result = JudgeSpecDefault.judge("Please help today.")

        bodies.call.first["model"].should eq(MODEL)
        result.urgent.as(CrystalLLM::Probability).probability.should eq(0.9)
        JudgeSpecDefault.model.should be_empty
      end
    end

    it "resolves the global default at each call, including inherited judges" do
      with_typesafe do |bodies|
        child = JudgeSpecDefaultChild.new
        CrystalLLM.config.default_judgment_model = MODEL
        child.judge("First")
        CrystalLLM.config.default_judgment_model = "jev-preview"
        child.judge("Second")

        bodies.call.map(&.["model"]).should eq([JSON::Any.new(MODEL), JSON::Any.new("jev-preview")])
      end
    end

    it "uses the default for one-off questions" do
      with_typesafe do |bodies|
        CrystalLLM.config.default_judgment_model = MODEL
        result = CrystalLLM.judge("Help", questions: {urgent: {type: :probability, instructions: "Is this urgent?"}})

        bodies.call.first["model"].should eq(MODEL)
        result.urgent.as(CrystalLLM::Probability).probability.should eq(0.9)
      end
    end

    it "uses an isolated context default for classes and one-off questions" do
      with_typesafe do |bodies|
        CrystalLLM.config.default_judgment_model = MODEL
        context = CrystalLLM.context { |config| config.default_judgment_model = "jev-preview" }

        JudgeSpecDefault.judge("Help", context: context)
        context.judge("Help", questions: {urgent: {type: :probability, instructions: "Is this urgent?"}})

        bodies.call.map(&.["model"]).should eq([JSON::Any.new("jev-preview")] * 2)
        CrystalLLM.config.default_judgment_model.should eq(MODEL)
      end
    end

    it "prefers a class model over the default and a call model over both" do
      with_typesafe do |bodies|
        CrystalLLM.config.default_judgment_model = "jev-preview"
        JudgeSpecOverridden.model(MODEL)
        JudgeSpecOverridden.judge("First")
        JudgeSpecOverridden.judge("Second", model: "jev-preview")

        bodies.call.map(&.["model"]).should eq([JSON::Any.new(MODEL), JSON::Any.new("jev-preview")])
      end
    end

    it "uses the default when a call explicitly resets the model to nil" do
      with_typesafe do |bodies|
        CrystalLLM.config.default_judgment_model = "jev-preview"
        JudgeSpecOverridden.model(MODEL)
        JudgeSpecOverridden.judge("Help", model: nil)

        bodies.call.first["model"].should eq("jev-preview")
      end
    end

    it "requires a model when the default is unset" do
      with_typesafe do |bodies|
        CrystalLLM.config.default_judgment_model = ""

        expect_raises(ArgumentError, /model/) { JudgeSpecDefault.judge("Help") }
        bodies.call.should be_empty
        JudgeSpecDefault.judge("Help", model: MODEL).should be_a(CrystalLLM::Judgment)
      end
    end
  end

  it "rejects unsupported providers through the provider contract" do
    CrystalLLM::Provider.register(:anthropic, CrystalLLM::Providers::Anthropic)
    CrystalLLM.config.anthropic_api_key = "test"

    expect_raises(CrystalLLM::Error, /doesn't support judgments/) do
      JudgeSpecTriage.judge("Help", model: "claude-haiku-4-5", provider: :anthropic)
    end
  end

  describe "when the provider bills a judgment it cannot parse" do
    it "records the usage System One reported on the failed attempt" do
      body = {model: MODEL, answers: {urgent: {type: "choice", choice: "Salary", probabilities: {Salary: 0.9}}},
              usage: {input_tokens: 120, output_tokens: 0}}
      with_typesafe(body) do
        recorder = FakeOps::Recorder.new
        context = CrystalLLM.context { |config| config.instrumenter = recorder }

        expect_raises(CrystalLLM::Error, /System One returned an invalid judgment/) do
          JudgeSpecTriage.judge("Help", context: context)
        end
        usage = events(recorder, "usage.crystal_llm")
        usage.size.should eq(1)
        {usage.first["operation"], usage.first["status"]}.should eq({"judgment", "failed"})
        tokens = usage.first["tokens"].as(CrystalLLM::Tokens)
        {tokens.input, tokens.output}.should eq({120, 0})
      end
    end

    it "records the usage OpenAI Decisions reported on the failed attempt" do
      body = {model: "gpt-6-luna", answers: [{name: "other"}], usage: {input_tokens: 80, output_tokens: 2}}
      CompatSpec.with_server(FakeLLM.json(body)) do |base, _requests|
        CrystalLLM::Provider.register(:openai, CrystalLLM::Providers::OpenAI)
        recorder = FakeOps::Recorder.new
        context = CrystalLLM.context do |config|
          config.instrumenter = recorder
          config.openai_api_key = "test"
          config.openai_api_base = base
        end

        expect_raises(CrystalLLM::Error, /OpenAI Decisions returned an invalid judgment/) do
          JudgeSpecTriage.judge("Help", model: "gpt-6-luna", provider: :openai, assume_model_exists: true,
            context: context)
        end
        usage = events(recorder, "usage.crystal_llm")
        usage.size.should eq(1)
        {usage.first["operation"], usage.first["status"]}.should eq({"judgment", "failed"})
        tokens = usage.first["tokens"].as(CrystalLLM::Tokens)
        {tokens.input, tokens.output}.should eq({80, 2})
      end
    end
  end

  it "lets OpenAI reject chat models through Decisions" do
    message = "The model `gpt-5.4` does not exist or you do not have access to it."
    reply = FakeLLM.json({error: {message: message}}, status: 404)
    CompatSpec.with_server(reply) do |base, requests|
      CrystalLLM::Provider.register(:openai, CrystalLLM::Providers::OpenAI)
      CompatSpec.configure do |config|
        config.openai_api_key = "test"
        config.openai_api_base = base
      end

      expect_raises(CrystalLLM::Error, /does not exist/) do
        JudgeSpecTriage.judge("Help", model: "gpt-5.4", provider: :openai, assume_model_exists: true)
      end
      requests.size.should eq(1)
    end
  end

  describe "with options named like top-level methods" do
    it "declares them without calling the methods" do
      body = {model: MODEL, answers: {urgent: {type: "noul", noul: 0.9},
                                      category: {type: "choice", choice: "format", confidence: 0.8,
                                                 probabilities: {system: 0.1, format: 0.9}}},
              usage: {input_tokens: 100, output_tokens: 10}}
      with_typesafe(body) do |bodies|
        directory = File.tempname("crystal_llm-judge-spec")
        Dir.mkdir(directory)
        begin
          command = "touch #{File.join(directory, "ran")}"
          label = "Formatting problems"
          JudgeSpecKernelNames.choice :category, "What is this about?" do
            system command
            format label
          end

          JudgeSpecKernelNames.judge("Help").category.as(CrystalLLM::Choice).choice.should eq("format")
          Dir.children(directory).should be_empty
          bodies.call.first["questions"]["category"]["criteria"].should eq(
            JSON.parse({system: command, format: label}.to_json))
        ensure
          FileUtils.rm_rf(directory)
        end
      end
    end
  end

  describe "with all question types" do
    it "preserves structured criteria, typed choices, fractional scores, distributions, and confidence" do
      body = {
        model:   MODEL,
        answers: {
          urgent:      {type: "noul", noul: 0.9},
          department:  {type: "choice", choice: "billing", probabilities: {billing: 0.9, other: 0.1}, confidence: 0.8},
          frustration: {type: "score", score: 0.25, confidence: 0.5, probabilities: {"0": 0.75, "1": 0.25},
                        legend: {"0": {description: "Calm"}, "1": %w[Angry Hostile]}},
        },
        usage: {input_tokens: 200, output_tokens: 30},
      }
      with_typesafe(body) do |bodies|
        result = JudgeSpecAllTypes.judge("Help")

        bodies.call.first["questions"]["department"]["criteria"].should eq(JSON.parse(
          %({"billing": {"handles": ["Charges", "Refunds"], "excludes": "Account access"}, "other": null})))
        bodies.call.first["questions"]["department"]["instructions"].should eq(JSON.parse(%(["Which team?", "Pick one"])))
        department = result.department.as(CrystalLLM::Choice)
        department.choice.should eq("billing")
        department.probabilities.should eq({"billing" => 0.9, "other" => 0.1})
        department.confidence.should eq(0.8)
        frustration = result.frustration.as(CrystalLLM::Score)
        frustration.score.should eq(0.25)
        frustration.levels.should eq([JSON.parse(%({"description": "Calm"})), JSON.parse(%(["Angry", "Hostile"]))])
        frustration.probabilities.should eq({0 => 0.75, 1 => 0.25})
        frustration.confidence.should eq(0.5)
      end
    end
  end

  describe "typed readers" do
    it "reads each declared question with its answer type" do
      with_typesafe(JudgeSpecAllTypesBody) do
        result = JudgeSpecAllTypes.judge("Help")

        typeof(result.urgent).should eq(CrystalLLM::Probability)
        typeof(result.department).should eq(CrystalLLM::Choice)
        typeof(result.frustration).should eq(CrystalLLM::Score)
        result.urgent.probability.should eq(0.9)
        result.department.choice.should eq("billing")
        result.frustration.score.should eq(0.25)
      end
    end

    it "returns the judge's Judgment subclass with its accounting" do
      with_typesafe do
        result = JudgeSpecTriage.judge("Please help today.")

        result.should be_a(JudgeSpecTriage::Judgment)
        result.should be_a(CrystalLLM::Judgment)
        result.model.should eq(MODEL)
        result.tokens.input.should eq(100)
        result.crystal_llm_usage_entries.first.operation.should eq("judgment")
      end
      body = {model: MODEL, answers: {team: {type: "choice", choice: "billing", confidence: 0.8,
                                             probabilities: {billing: 1.0}}},
              usage: {input_tokens: 1, output_tokens: 1}}
      with_typesafe(body) do
        typed = JudgeSpecTyped.new(teams: %w[billing], tier: "pro").judge("Help")

        typed.should be_a(JudgeSpecTyped::Judgment)
        typed.team.choice.should eq("billing")
      end
    end

    it "inherits the parent's readers and lets a subclass retype a question" do
      {{ JudgeSpecChild::Judgment.superclass }}.should eq(JudgeSpecTriage::Judgment)
      {{ JudgeSpecTriage::Judgment.superclass }}.should eq(CrystalLLM::Judge::Judgment)
      {{ CrystalLLM::Judge::Judgment.superclass }}.should eq(CrystalLLM::Judgment)
      body = {model: MODEL, answers: {urgent: {type: "choice", choice: "now", confidence: 0.8,
                                               probabilities: {now: 0.8, later: 0.2}}},
              usage: {input_tokens: 1, output_tokens: 1}}
      with_typesafe(body) do
        JudgeSpecRedeclared.judge("Help").urgent.choice.should eq("now")
      end
    end

    it "keeps conflicting and non-identifier names on the untyped readers" do
      body = {model: MODEL, answers: {urgent: {type: "noul", noul: 0.9},
                                      model: {type: "score", score: 1.0, confidence: 0.5,
                                              probabilities: {"0": 0.0, "1": 1.0},
                                              legend: {"0": "Small", "1": "Large"}},
                                      "needs review": {type: "choice", choice: "yes", confidence: 0.6,
                                                       probabilities: {yes: 0.6, no: 0.4}}},
              usage: {input_tokens: 1, output_tokens: 1}}
      with_typesafe(body) do
        result = JudgeSpecReaders.judge("Help")

        result.model.should eq(MODEL)
        result["model"].as(CrystalLLM::Score).score.should eq(1.0)
        result["needs review"].as(CrystalLLM::Choice).choice.should eq("yes")
        result.urgent.probability.should eq(0.9)
      end
    end

    it "keeps untyped readers for questions passed with the call" do
      body = {model: MODEL, answers: {urgent: {type: "noul", noul: 0.9}, spam: {type: "noul", noul: 0.1}},
              usage: {input_tokens: 1, output_tokens: 1}}
      with_typesafe(body) do
        result = JudgeSpecTriage.judge("Help", questions: {spam: {type: :probability, instructions: "Spam?"}})

        result.spam.as(CrystalLLM::Probability).probability.should eq(0.1)
        result.urgent.probability.should eq(0.9)
      end
    end
  end
end
