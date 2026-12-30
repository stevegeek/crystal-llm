# ported from spec/ruby_llm/protocols/chat_completions/models_spec.rb @ ruby_llm 2.3.0.

require "../../spec_helper"
require "../../support/openai_provider"

private def parse_models(body : String) : Array(CrystalLLM::Model)
  OpenAISpec.chat_completions.parse_list_models_response(OpenAISpec.response(JSON.parse(body)), "openai")
end

private LISTING = %({"data": [
  {"id": "gpt-3.5-turbo-0125", "created": 1741110400, "object": "model", "owned_by": "system"},
  {"id": "omni-moderation-latest", "created": 1741110401, "object": "model", "owned_by": "system"}]})

private def parsed_model(id : String) : CrystalLLM::Model
  parse_models(LISTING).find! { |entry| entry.id == id }
end

describe CrystalLLM::Protocols::ChatCompletions::Models do
  describe "#parse_list_models_response" do
    it "keeps only metadata the provider reports" do
      model = parsed_model("gpt-3.5-turbo-0125")

      model.name.should eq("gpt-3.5-turbo-0125")
      model.provider.should eq("openai")
      model.created_at.should eq(Time.unix(1_741_110_400))
      model.family.should be_nil
      model.context_window.should be_nil
      model.max_output_tokens.should be_nil
      model.capabilities.should be_empty
      model.pricing.to_h.should be_empty
      model.metadata.should eq(JSON.parse(%({"object": "model", "owned_by": "system"})).as_h)
    end

    it "does not guess metadata from a model id" do
      model = parse_models(%({"data": [{"id": "gpt-5.4-nano-2026-03-17", "created": 1741110402, "object": "model",
        "owned_by": "system"}]})).first

      model.context_window.should be_nil
      model.max_output_tokens.should be_nil
      model.capabilities.should be_empty
      model.pricing.to_h.should be_empty
    end

    it "keeps the retirement date the provider reports" do
      model = parse_models(%({"data": [{"id": "gpt-5-codex", "created": 1741110403, "object": "model",
        "owned_by": "system", "shutdown_date": "2026-07-23"}]})).first

      model.metadata.should eq(JSON.parse(
        %({"object": "model", "owned_by": "system", "shutdown_date": "2026-07-23"})).as_h)
    end

    it "omits the retirement date for providers that do not report one" do
      parsed_model("gpt-3.5-turbo-0125").metadata.has_key?("shutdown_date").should be_false
    end

    it "is empty for a listing without data" do
      parse_models("{}").should be_empty
    end
  end

  describe "#list_models" do
    it "gets the provider's models" do
      OpenAISpec.with_server(FakeLLM.json(LISTING)) do |provider, requests|
        models = CrystalLLM::Protocols::ChatCompletions.new(provider).list_models

        models.map(&.id).should eq(%w[gpt-3.5-turbo-0125 omni-moderation-latest])
        requests.first.method.should eq("GET")
        requests.first.resource.should eq("/v1/models")
      end
    end
  end
end
