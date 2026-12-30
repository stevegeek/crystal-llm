# ported from spec/ruby_llm/providers/azure/decisions_spec.rb @ ruby_llm 2.3.0
#
# Its two live examples are not ported.
require "../../spec_helper"
require "../../support/azure_provider"
require "../../support/judge_helpers"

private MODEL_ID = "gpt-6-luna"

private def questions : Hash(String, CrystalLLM::Judge::Question)
  JudgeSpec.questions(AzureSpec.json({urgent: {type: "probability", instructions: "Does this need attention today?"}}))
end

private def decision(probability : Float64) : FakeLLM::Reply
  FakeLLM.json({model: MODEL_ID, answers: [{type: "predicate", name: "urgent", probability: probability}],
                usage: {input_tokens: 40, output_tokens: 0}})
end

describe CrystalLLM::Providers::Azure::Decisions do
  before_each { CrystalLLM::Provider.register(:azure, CrystalLLM::Providers::Azure) }

  describe "#judgment_url" do
    it "posts to the openai/v1 decisions endpoint from a resource, openai/v1, or deployment base" do
      urls = %w[
        https://res.openai.azure.com
        https://res.openai.azure.com/openai/v1
        https://res.openai.azure.com/openai/v1/?api-version=preview
        https://res.openai.azure.com/openai/deployments/luna
      ].map { |base| CrystalLLM::Providers::Azure::Decisions.new(AzureSpec.provider(base)).judgment_url }

      urls.uniq.should eq(["https://res.openai.azure.com/openai/v1/decisions?api-version=v1"])
    end
  end

  it "names the v1 API version over a dated one the configured base carries" do
    AzureSpec.with_server(decision(0.9)) do |base, requests|
      AzureSpec.configure("#{base}/openai/deployments/luna/chat/completions?api-version=2024-05-01-preview")

      CrystalLLM::Judgment.judge("Please help today.", model: MODEL_ID, provider: :azure, questions: questions)

      requests.size.should eq(1)
      requests.first.resource.should eq("/openai/v1/decisions?api-version=v1")
    end
  end

  it "routes judgments to Decisions even when chat uses a configured protocol" do
    AzureSpec.with_server(decision(0.9)) do |base, requests|
      AzureSpec.configure(base, protocol: "responses")

      result = CrystalLLM::Judgment.judge("Please help today.", model: MODEL_ID, provider: :azure, questions: questions)

      result["urgent"].as(CrystalLLM::Probability).probability.should eq(0.9)
      requests.size.should eq(1)
      requests.first.resource.should eq("/openai/v1/decisions?api-version=v1")
      requests.first.headers["api-key"].should eq("test-key")
      JSON.parse(requests.first.body).should eq(AzureSpec.json({
        model: MODEL_ID, input: "Please help today.",
        questions: [{type: "predicate", name: "urgent", instructions: "Does this need attention today?"}],
      }))
    end
  end

  it "prices usage from the model registry" do
    AzureSpec.with_server(decision(0.9)) do |base, _requests|
      AzureSpec.configure(base)

      result = CrystalLLM::Judgment.judge("Please help today.", model: MODEL_ID, provider: :azure, questions: questions)

      registry_model = CrystalLLM.models.find(MODEL_ID, provider: :azure)
      result.tokens.input.should eq(40)
      result.cost.total.should eq(CrystalLLM::Cost.new(tokens: result.tokens, model: registry_model).total)
    end
  end

  it "reports normalized Azure errors" do
    reply = FakeLLM.json({error: {code: "401", message: "Access denied due to invalid subscription key"}}, status: 401)
    AzureSpec.with_server(reply) do |base, _requests|
      AzureSpec.configure(base)

      expect_raises(CrystalLLM::UnauthorizedError, "Access denied due to invalid subscription key") do
        CrystalLLM::Judgment.judge("Help", model: MODEL_ID, provider: :azure, questions: questions)
      end
    end
  end
end
