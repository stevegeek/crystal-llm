# ported from spec/ruby_llm/model_spec.rb @ ruby_llm 2.3.0.

require "./spec_helper"

private BASE = %({
  "id": "gpt-5", "name": "GPT-5", "provider": "openai", "family": "gpt",
  "created_at": "2026-02-20 00:00:00 UTC", "context_window": 400000, "max_output_tokens": 128000,
  "knowledge_cutoff": "2025-10-01",
  "modalities": {"input": ["text", "image"], "output": ["text"]},
  "capabilities": ["function_calling", "streaming", "vision", "structured_output"],
  "pricing": {"text_tokens": {"standard": {"input_per_million": 2.5, "output_per_million": 10.0}}},
  "metadata": {
    "description": "A test model",
    "reasoning_options": [{"type": "effort", "values": ["low", "medium", "high"]}, {"type": "budget_tokens", "min": 1024}]
  }
})

private def build(overrides : String = "{}") : CrystalLLM::Model
  CrystalLLM::Model.new(json_hash(BASE).merge(json_hash(overrides)))
end

private def entry(**options) : CrystalLLM::Accounting::Usage::Entry
  CrystalLLM::Accounting::Usage::Entry.new(**options, operation: :chat, provider: "openai", model: "gpt-5")
end

# A result that carries its provider attempts, as a chat or message does.
private class SpecResult
  include CrystalLLM::Accounting::Usage::Result
end

private class SpecOpenAI < CrystalLLM::Provider
  def self.display_name : String
    "OpenAI"
  end
end

# Serves the deployment "prod" from the model "gpt-5".
private class SpecAzure < CrystalLLM::Provider
  def self.deployed_model_id(model_id : String, config : CrystalLLM::Configuration? = nil) : String?
    model_id == "prod" ? "gpt-5" : nil
  end
end

describe CrystalLLM::Model do
  describe "#initialize" do
    it "assigns basic attributes" do
      model = build
      model.id.should eq("gpt-5")
      model.name.should eq("GPT-5")
      model.provider.should eq("openai")
      model.family.should eq("gpt")
      model.context_window.should eq(400_000)
      model.max_output_tokens.should eq(128_000)
    end

    it "parses created_at and knowledge_cutoff" do
      model = build
      model.created_at.should eq(Time.utc(2026, 2, 20))
      model.knowledge_cutoff.should eq(Time.utc(2025, 10, 1))
    end

    it "normalizes time to UTC" do
      model = build(%({"created_at": "2026-02-20 00:00:00 +0700"}))
      model.created_at.not_nil!.utc?.should be_true
      model.created_at.should eq(Time.utc(2026, 2, 19, 17, 0, 0))
    end

    it "builds modalities and pricing" do
      model = build
      model.modalities.input.should eq(%w[text image])
      model.modalities.output.should eq(%w[text])
      model.pricing.text_tokens.input.should eq(2.5)
    end

    it "defaults missing optional fields" do
      minimal = model_from(%({"id": "test", "name": "Test", "provider": "openai"}))
      minimal.capabilities.should be_empty
      minimal.metadata.should be_empty
      minimal.reasoning_options.should be_empty
      minimal.modalities.input.should be_empty
      minimal.created_at.should be_nil
      minimal.context_window.should be_nil
    end

    it "requires an id and a provider" do
      expect_raises(ArgumentError, "needs an id") { model_from(%({"provider": "openai"})) }
      expect_raises(ArgumentError, "needs a provider") { model_from(%({"id": "test"})) }
    end

    it "does not change the data it was given" do
      data = json_hash(BASE)
      before = data.to_json
      CrystalLLM::Model.new(data)
      data.to_json.should eq(before)
    end
  end

  describe ".build" do
    it "builds a model from typed values" do
      model = CrystalLLM::Model.build(
        id: "custom", provider: "openai", name: "Custom", context_window: 1000,
        created_at: Time.utc(2026, 1, 2), knowledge_cutoff: "2025-06-01",
        modalities: CrystalLLM::Model::Modalities.new(input: %w[text], output: %w[embeddings]),
        capabilities: %w[streaming],
        pricing: json_hash(%({"text_tokens": {"standard": {"input_per_million": 1}}}))
      )

      model.context_window.should eq(1000)
      model.created_at.should eq(Time.utc(2026, 1, 2))
      model.knowledge_cutoff.should eq(Time.utc(2025, 6, 1))
      model.type.should eq("embedding")
      model.price(:input).should eq(1.0)
      CrystalLLM::Model.new(model.to_h).to_h.should eq(model.to_h)
    end
  end

  describe ".default" do
    it "creates a model with assumed capabilities" do
      model = CrystalLLM::Model.default("my-custom-model", "openai")
      model.id.should eq("my-custom-model")
      model.name.should eq("My custom model")
      model.provider.should eq("openai")
      model.capabilities.should contain("function_calling")
      model.capabilities.should contain("streaming")
      model.metadata.has_key?("warning").should be_true
    end
  end

  describe "#supports?" do
    it "returns true for included capabilities, as symbol or string" do
      model = build
      model.supports?(:function_calling).should be_true
      model.supports?("streaming").should be_true
    end

    it "returns false for capabilities absent from the registry data" do
      build.supports?(:batch).should be_false
      build(%({"capabilities": ["streaming"]})).supports?(:vision).should be_false
    end

    it "handles capabilities that are an object rather than an array" do
      build(%({"capabilities": {"chat": true, "streaming": true}})).supports?(:vision).should be_false
    end
  end

  describe "#deprecated?" do
    it "returns false without a shutdown date or a deprecated status" do
      build.deprecated?.should be_false
      build.shutdown_date.should be_nil
    end

    it "returns true with the shutdown date the provider announced" do
      retiring = build(%({"metadata": {"shutdown_date": "2026-12-11"}}))

      retiring.deprecated?.should be_true
      retiring.shutdown_date.should eq(Time.utc(2026, 12, 11))
    end

    it "reads a shutdown date that is not a date as none" do
      odd = build(%({"metadata": {"shutdown_date": "unknown"}}))

      odd.shutdown_date.should be_nil
      odd.deprecated?.should be_false
    end

    it "returns true when models.dev marks the model deprecated" do
      build(%({"metadata": {"status": "deprecated"}})).deprecated?.should be_true
      build(%({"metadata": {"status": "beta"}})).deprecated?.should be_false
    end
  end

  describe "#unlisted?" do
    it "returns false for a model the provider still lists" do
      model = build
      model.unlisted?.should be_false
      model.to_h.has_key?("unlisted_at").should be_false
    end

    it "returns true once the registry reports the time the provider stopped listing it" do
      gone = build(%({"unlisted_at": "2026-02-20 00:00:00 +0700"}))
      gone.unlisted?.should be_true
      gone.unlisted_at.should eq(Time.utc(2026, 2, 19, 17))
      gone.to_h["unlisted_at"].should eq(JSON::Any.new("2026-02-19 17:00:00 UTC"))
    end
  end

  describe "#reasoning_options" do
    it "normalizes metadata reasoning options" do
      build.reasoning_options.should eq([
        json_hash(%({"type": "effort", "values": ["low", "medium", "high"]})),
        json_hash(%({"type": "budget_tokens", "min": 1024})),
      ])
    end

    it "accepts top-level reasoning options and stores them in metadata" do
      model = build(%({"reasoning_options": [{"type": "effort", "values": ["low", "high"]}], "metadata": {}}))
      model.reasoning_options.should eq([json_hash(%({"type": "effort", "values": ["low", "high"]}))])
      model.metadata["reasoning_options"].should eq(JSON.parse(%([{"type": "effort", "values": ["low", "high"]}])))
    end

    it "prefers top-level reasoning options over metadata when both are present" do
      model = build(%({"reasoning_options": [{"type": "effort", "values": ["low", "high"]}],
        "metadata": {"reasoning_options": [{"type": "budget_tokens", "min": 1024}]}}))
      model.reasoning_options.should eq([json_hash(%({"type": "effort", "values": ["low", "high"]}))])
    end

    it "normalizes option values to strings" do
      model = build(%({"metadata": {"reasoning_options": [{"type": "effort", "values": [1, true]}, "junk"]}}))
      model.reasoning_options.should eq([json_hash(%({"type": "effort", "values": ["1", "true"]}))])
    end

    it "returns options and their values by type" do
      model = build
      model.reasoning_option(:budget_tokens).should eq(json_hash(%({"type": "budget_tokens", "min": 1024})))
      model.reasoning_option("none").should be_nil
      model.reasoning_option_values(:effort).should eq(%w[low medium high])
      model.reasoning_option_values(:budget_tokens).should be_empty
    end
  end

  describe "#type" do
    {
      %w[text]            => "chat",
      %w[embeddings]      => "embedding",
      %w[image]           => "image",
      %w[text image]      => "image",
      %w[text audio]      => "audio",
      %w[text embeddings] => "embedding",
      %w[text moderation] => "moderation",
      %w[video]           => "video",
      %w[rerank]          => "rerank",
      %w[judgment]        => "judgment",
    }.each do |output, type|
      it "returns #{type} for #{output.join("+")} output models" do
        build(%({"modalities": {"input": ["text"], "output": #{output.to_json}}})).type.should eq(type)
      end
    end
  end

  describe "#label" do
    it "returns the provider slug and model name for an unregistered provider" do
      build.label.should eq("openai - GPT-5")
    end

    it "uses the display name of the registered provider" do
      CrystalLLM::Provider.register(:openai, SpecOpenAI)
      build.label.should eq("OpenAI - GPT-5")
      build.provider_class.should eq(SpecOpenAI)
    end
  end

  describe "#price" do
    it "returns the standard text-token price for a kind" do
      model = build
      model.price(:input).should eq(2.5)
      model.price("output").should eq(10.0)
    end

    it "reads cache read and write prices" do
      cached = build(%({"pricing": {"text_tokens": {"standard": {
        "cache_read_input_per_million": 0.5, "cache_write_input_per_million": 2.5}}}}))
      cached.price(:cache_read).should eq(0.5)
      cached.price(:cache_write).should eq(2.5)
    end

    it "raises for an unknown kind" do
      expect_raises(ArgumentError, "Unknown price kind: :bogus. Valid kinds: input, output, cache_read, cache_write") do
        build.price(:bogus)
      end
    end
  end

  describe "configured prices" do
    it "replace the registry's prices, for the provider they were set on" do
      model = build
      CrystalLLM.config.price "gpt-5", provider: :openai, text_tokens: {standard: {input_per_million: 1, output_per_million: 4}}

      model.price(:input).should eq(1.0)
      model.price(:output).should eq(4.0)
      model.registry_pricing.text_tokens.input.should eq(2.5)
      model.configured_prices?.should be_true
      model.cost_for(CrystalLLM::Tokens.new(input: 1_000_000)).total.should eq(1.0)
      model.to_h["pricing"].should eq(JSON.parse(%({"text_tokens": {"standard": {"input_per_million": 2.5, "output_per_million": 10.0}}})))

      other = build(%({"provider": "azure"}))
      other.price(:input).should eq(2.5)
      other.configured_prices?.should be_false
    end

    it "follow later changes to the configuration" do
      model = build
      CrystalLLM.config.price "gpt-5", provider: :openai, text_tokens: {standard: {input_per_million: 1}}
      model.price(:input).should eq(1.0)
      CrystalLLM.config.price "gpt-5", provider: :openai, text_tokens: {standard: {input_per_million: 0.5}}
      model.price(:input).should eq(0.5)
      model.price(:output).should eq(10.0)
    end

    it "move a reasoning price that follows the output price" do
      model = build(%({"pricing": {"text_tokens": {"standard": {"output_per_million": 10.0, "reasoning_output_per_million": 10.0}}}}))
      CrystalLLM.config.price "gpt-5", provider: :openai, text_tokens: {standard: {output_per_million: 4}}

      model.pricing.text_tokens.reasoning_output.should eq(4.0)
    end

    it "price a unit the registry has no price for" do
      model = build
      CrystalLLM.config.price "gpt-5", provider: :openai, characters: {standard: {input_per_million: 30}}

      model.cost_for(CrystalLLM::Tokens.new(characters: 1_000)).characters.not_nil!.should be_close(0.03, 1e-12)
    end

    it "reach a model through an alias of its id" do
      resolved = CrystalLLM::Models::Aliases.aliases.first
      alias_name, providers = resolved
      provider, id = providers.first
      model = model_from(%({"id": #{id.to_json}, "name": "Aliased", "provider": #{provider.to_json}}))
      CrystalLLM.config.price alias_name, provider: provider, text_tokens: {standard: {input_per_million: 7}}

      model.price(:input).should eq(7.0)
    end

    it "reach a deployment under the name it is called by and the model it runs" do
      CrystalLLM::Provider.register(:azure, SpecAzure)
      deployment = build(%({"id": "prod", "provider": "azure"}))
      CrystalLLM.config.price "gpt-5", provider: :azure, text_tokens: {standard: {input_per_million: 3, output_per_million: 9}}
      CrystalLLM.config.price "prod", provider: :azure, text_tokens: {standard: {input_per_million: 2}}

      deployment.price(:input).should eq(2.0)
      deployment.price(:output).should eq(9.0)
    end
  end

  describe "#cost_for" do
    it "builds a Cost for the supplied tokens" do
      build.cost_for(CrystalLLM::Tokens.new(input: 1_000, output: 2_000)).total.should eq(0.0225)
    end

    it "builds a Cost from batch pricing when requested" do
      model = build(%({"pricing": {"text_tokens": {
        "standard": {"input_per_million": 2.5, "output_per_million": 10.0},
        "batch": {"input_per_million": 1.25, "output_per_million": 5.0}}}}))
      model.cost_for(CrystalLLM::Tokens.new(input: 1_000, output: 2_000), tier: :batch).total.should eq(0.01125)
    end

    it "leaves batch amounts unknown when the model has no batch price" do
      cost = build.cost_for(CrystalLLM::Tokens.new(input: 1_000, output: 2_000), tier: :batch)
      cost.input.should be_nil
      cost.output.should be_nil
      cost.total.should be_nil
    end

    it "prices each request of a result at its own context tier" do
      model = build(%({"pricing": {"text_tokens": {
        "standard": {"input_per_million": 1.0, "output_per_million": 2.0},
        "long_context": {"input_per_million": 10.0, "output_per_million": 20.0},
        "long_context_threshold": 1000}}}))
      result = SpecResult.new
      result.crystal_llm_usage_entries = [600, 600].map do |input|
        entry(status: :succeeded, tokens: CrystalLLM::Tokens.new(input: input, output: 0))
      end

      model.cost_for(result).total.not_nil!.should be_close(0.0012, 1e-12)
    end

    it "leaves the total unknown without tokens" do
      build.cost_for(nil).total.should be_nil
    end

    it "prices the tokens with its own rates when a provider reported what it charged" do
      model = build(%({"pricing": {"text_tokens": {"standard": {"input_per_million": 1.0, "output_per_million": 2.0}}}}))
      tokens = CrystalLLM::Tokens.new(input: 1_000_000, reported_cost: 9.99)
      message = CrystalLLM::Message.new(role: :assistant, content: "Hi",
        usage_entries: [entry(status: :succeeded, tokens: tokens)])

      model.cost_for(tokens).total.should eq(1.0)
      model.cost_for(message).total.should eq(1.0)
    end

    it "keeps the total unknown when a request has no tokens to price" do
      message = CrystalLLM::Message.new(role: :assistant, content: "Hi", usage_entries: [
        entry(status: :succeeded, tokens: CrystalLLM::Tokens.new(input: 10)),
        entry(status: :succeeded, tokens: CrystalLLM::Tokens.new(reported_cost: 1.0)),
      ])

      build.cost_for(message).total.should be_nil
    end

    it "keeps a total unknown when one request has unknown usage" do
      model = build(%({"pricing": {"text_tokens": {"standard": {"input_per_million": 1.0, "output_per_million": 2.0}}}}))
      result = SpecResult.new
      result.crystal_llm_usage_entries = [
        entry(status: :failed), entry(status: :succeeded, tokens: CrystalLLM::Tokens.new(input: 10)),
      ]

      model.cost_for(result).total.should be_nil
    end

    it "keeps a total unknown when a request has only a recorded cost it cannot reprice" do
      result = SpecResult.new
      result.crystal_llm_usage_entries = [
        entry(cost: CrystalLLM::Cost.from_h({total: 0.0042})),
        entry(status: :succeeded, tokens: CrystalLLM::Tokens.new(input: 10)),
      ]

      build.cost_for(result).total.should be_nil
    end

    it "hydrates long_context pricing from metadata.cost when pricing lacks it" do
      model = build(%({
        "pricing": {"text_tokens": {"standard": {"input_per_million": 5.0, "output_per_million": 30.0}}},
        "metadata": {"cost": {"input": 5.0, "output": 30.0,
          "tiers": [{"input": 10.0, "output": 45.0, "tier": {"type": "context", "size": 272000}}]}}}))

      text = model.pricing.to_h["text_tokens"].as_h
      text["long_context"].should eq(JSON.parse(%({"input_per_million": 10.0, "output_per_million": 45.0})))
      text["long_context_threshold"].should eq(JSON::Any.new(272_000_i64))
      model.cost_for(CrystalLLM::Tokens.new(input: 500_000, output: 10_000)).total.not_nil!
        .should be_close(5.45, 0.0000000001)
    end

    it "prices each of several context tiers" do
      model = build(%({
        "pricing": {"text_tokens": {"standard": {"input_per_million": 1.0}}},
        "metadata": {"cost": {"input": 1.0, "tiers": [
          {"input": 2.0, "tier": {"type": "context", "size": 1000}},
          {"input": 4.0, "tier": {"type": "context", "size": 5000}}]}}}))

      model.cost_for(CrystalLLM::Tokens.new(input: 500)).input.not_nil!.should be_close(0.0005, 1e-12)
      model.cost_for(CrystalLLM::Tokens.new(input: 2_000)).input.not_nil!.should be_close(0.004, 1e-12)
      model.cost_for(CrystalLLM::Tokens.new(input: 10_000)).input.not_nil!.should be_close(0.04, 1e-12)
      model.to_h["pricing"].as_h["text_tokens"].as_h.has_key?("context_tiers").should be_false
    end

    it "reads the over-200k rates of older cost metadata" do
      model = build(%({
        "pricing": {"text_tokens": {"standard": {"input_per_million": 1.0}}},
        "metadata": {"cost": {"input": 1.0, "context_over_200k": {"input": 2.0}}}}))

      model.pricing.text_tokens.long_context_threshold.should eq(200_000)
      model.pricing.text_tokens.long_context.not_nil!.input_per_million.should eq(2.0)
    end
  end

  describe "#to_h" do
    it "returns the registry entry" do
      hash = build.to_h
      hash.keys.should eq(%w[id name provider family created_at context_window max_output_tokens knowledge_cutoff
        modalities capabilities pricing metadata])
      hash["id"].should eq(JSON::Any.new("gpt-5"))
      hash["created_at"].should eq(JSON::Any.new("2026-02-20 00:00:00 UTC"))
      hash["knowledge_cutoff"].should eq(JSON::Any.new("2025-10-01"))
      hash["capabilities"].as_a.map(&.as_s).should contain("function_calling")
      hash.has_key?("reasoning_options").should be_false
      hash["metadata"].as_h["reasoning_options"].as_a.size.should eq(2)
    end

    it "round-trips through new" do
      model = build
      CrystalLLM::Model.new(model.to_h).to_h.should eq(model.to_h)
    end
  end

  it "inspects as its identity" do
    build.inspect.should eq(%(#<CrystalLLM::Model id: "gpt-5", provider: "openai", name: "GPT-5">))
  end
end
