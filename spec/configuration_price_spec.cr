# ported from spec/ruby_llm/configuration_price_spec.rb @ ruby_llm 2.3.0
# Not ported: a Complex price ("raises on a price that is not a number"), which
# has no JSON form and does not compile.
# The lookups run against the bundled models.json and aliases.json, with the
# Azure, Anthropic, and Bedrock providers registered under their slugs.
# "declares prices without loading the registry" and "follows the prices of
# another global configuration" stand in for rspec's `allow(...).to receive`
# with spec-only readers of the registry instance and the global
# configuration; "reads the registry pricing as it is while no price is set"
# checks the pricing is the registry's own object (no spy on
# Provider.resolve).

require "./spec_helper"

class CrystalLLM::Models
  # Spec-only: whether the global registry was loaded.
  def self.spec_loaded? : Bool
    !@@instance.nil?
  end
end

module CrystalLLM
  # Spec-only: replaces the global configuration.
  def self.spec_config=(config : Configuration) : Nil
    @@config = config
  end
end

module ConfigurationPriceSpec
  STANDARD = %({"input_per_million": 0.2, "output_per_million": 1.2, "cache_read_input_per_million": 0.02,
                "cache_write_input_per_million": 0.25})

  def self.standard : Hash(String, JSON::Any)
    JSON.parse(STANDARD).as_h
  end

  def self.pricing : Hash(String, JSON::Any)
    JSON.parse(%({"text_tokens": {"standard": #{STANDARD},
      "batch": {"input_per_million": 0.1, "output_per_million": 0.6},
      "long_context": {"input_per_million": 0.4, "output_per_million": 1.8},
      "long_context_threshold": 272000}})).as_h
  end

  def self.priced_model(id : String, provider : String = "azure") : CrystalLLM::Model
    CrystalLLM::Model.build(id: id, name: id, provider: provider, pricing: pricing)
  end

  def self.model : CrystalLLM::Model
    priced_model("gpt-5.6-luna")
  end

  def self.cost(model : CrystalLLM::Model, tier : Symbol = :standard, category : Symbol = :text_tokens,
                input_details : Hash(String, Int32)? = nil, **tokens) : CrystalLLM::Cost
    CrystalLLM::Cost.new(tokens: CrystalLLM::Tokens.new(**tokens), model: model, tier: tier, category: category,
      input_details: input_details)
  end

  def self.price(**prices) : Nil
    CrystalLLM.config.price("gpt-5.6-luna", **prices, provider: :azure)
  end

  # A model with a context tier above 32,000 tokens and another above 256,000.
  def self.tiered : CrystalLLM::Model
    CrystalLLM::Model.build(id: "tiered", name: "Tiered", provider: "openrouter",
      pricing: json_hash(%({"text_tokens": {"standard": {"input_per_million": 0.03},
        "long_context": {"input_per_million": 0.1}, "long_context_threshold": 32000}})),
      metadata: json_hash(%({"cost": {"tiers": [
        {"input": 0.1, "output": 0.1, "tier": {"type": "context", "size": 32000}},
        {"input": 0.2, "output": 0.2, "tier": {"type": "context", "size": 256000}}]}})))
  end

  def self.rates(model : CrystalLLM::Model) : Array(Float64?)
    [50_000, 300_000, 2_000_000].map { |tokens| model.pricing.text_tokens.tier_for(tokens).not_nil!.input_per_million }
  end

  # A model priced for text and audio.
  def self.speaking_model : CrystalLLM::Model
    CrystalLLM::Model.build(id: "gpt-5.6-luna", name: "Luna", provider: "azure",
      pricing: json_hash(%({"text_tokens": {"standard": #{STANDARD}},
        "audio_tokens": {"standard": {"input_per_million": 32, "output_per_million": 64}}})))
  end

  def self.thinking_model(thinking : Float64) : CrystalLLM::Model
    thinking_pricing = {"text_tokens" => JSON::Any.new({
      "standard" => JSON::Any.new(standard.merge({"reasoning_output_per_million" => JSON::Any.new(thinking)})),
    })}
    CrystalLLM::Model.build(id: "gpt-5.6-luna", name: "Luna", provider: "azure", pricing: thinking_pricing)
  end

  def self.haiku : CrystalLLM::Model
    CrystalLLM.models.find("claude-haiku-4-5", provider: :anthropic)
  end

  def self.profile : CrystalLLM::Model
    CrystalLLM.models.find("claude-haiku-4-5", provider: :bedrock)
  end

  def self.register : Nil
    CrystalLLM::Provider.register(:azure, CrystalLLM::Providers::Azure)
    CrystalLLM::Provider.register(:anthropic, CrystalLLM::Providers::Anthropic)
    CrystalLLM::Provider.register(:bedrock, CrystalLLM::Providers::Bedrock)
  end
end

describe CrystalLLM::Configuration, "#price" do
  before_each { ConfigurationPriceSpec.register }

  model = -> { ConfigurationPriceSpec.model }

  it "replaces the prices it names and keeps the others" do
    CrystalLLM.config.price "gpt-5.6-luna", provider: :azure, text_tokens: {standard: {input_per_million: 0.24, output_per_million: 1.44}}

    expected = ConfigurationPriceSpec.standard.merge({"input_per_million"  => JSON::Any.new(0.24),
                                                      "output_per_million" => JSON::Any.new(1.44)})
    model.call.pricing.text_tokens.standard.not_nil!.to_h.should eq(expected)
  end

  it "sets every token price" do
    CrystalLLM.config.price "gpt-5.6-luna", provider: :azure, text_tokens: {standard: {input_per_million: 1, output_per_million: 2, cache_read_input_per_million: 3, cache_write_input_per_million: 4}}

    luna = model.call
    %i[input output cache_read cache_write].map { |kind| luna.price(kind) }.should eq([1, 2, 3, 4])
  end

  it "prices a model the registry has no price for" do
    reranker = CrystalLLM::Model.build(id: "Cohere-rerank-v4.0-fast", name: "Rerank", provider: "azure")

    CrystalLLM.config.price "Cohere-rerank-v4.0-fast", provider: :azure,
      search_units: {standard: {input_per_million: 2000}}

    ConfigurationPriceSpec.cost(reranker, search_units: 1000).total.should eq(2)
  end

  it "reaches every cost of the model" do
    CrystalLLM.config.price "gpt-5.6-luna", provider: :azure, text_tokens: {standard: {input_per_million: 0.24, output_per_million: 1.44}}

    model.call.cost_for(CrystalLLM::Tokens.new(input: 100_000, output: 100_000)).total.not_nil!
      .should be_close(0.168, 1e-9)
  end

  it "keeps the batch and long-context rates of the registry" do
    CrystalLLM.config.price "gpt-5.6-luna", provider: :azure, text_tokens: {standard: {input_per_million: 0.24}}

    ConfigurationPriceSpec.cost(model.call, tier: :batch, input: 1_000_000).input.should eq(0.1)
    ConfigurationPriceSpec.cost(model.call, input: 1_000_000).input.should eq(0.4)
  end

  describe "on the invoice" do
    it "prices text tokens" do
      ConfigurationPriceSpec.price(text_tokens: {standard: {
        input_per_million: 1, output_per_million: 2, cache_read_input_per_million: 3,
        cache_write_input_per_million: 4, reasoning_output_per_million: 5,
      }})

      cost = ConfigurationPriceSpec.cost(model.call, input: 50_000, output: 50_000, cache_read: 50_000,
        cache_write: 50_000, thinking: 50_000)
      {cost.input, cost.output, cost.cache_read, cost.cache_write, cost.thinking}.should eq({0.05, 0.1, 0.15, 0.2, 0.25})
    end

    it "prices text tokens above the long-context threshold" do
      ConfigurationPriceSpec.price(text_tokens: {long_context:           {input_per_million: 0.5, output_per_million: 2},
                                                 long_context_threshold: 100_000})

      cost = ConfigurationPriceSpec.cost(model.call, input: 200_000, output: 1_000_000)
      {cost.input, cost.output}.should eq({0.1, 2})
      ConfigurationPriceSpec.cost(model.call, input: 50_000).input.should eq(0.01)
      model.call.pricing.text_tokens.long_context_threshold.should eq(100_000)
    end

    describe "on a model with several context tiers" do
      it "keeps every tier while the long-context prices stay" do
        CrystalLLM.config.price "tiered", provider: :openrouter, text_tokens: {standard: {input_per_million: 0.04}}

        ConfigurationPriceSpec.rates(ConfigurationPriceSpec.tiered).should eq([0.1, 0.2, 0.2])
      end

      it "replaces every tier with the one it sets" do
        CrystalLLM.config.price "tiered", provider: :openrouter,
          text_tokens: {long_context: {input_per_million: 0.5}, long_context_threshold: 100_000}

        ConfigurationPriceSpec.rates(ConfigurationPriceSpec.tiered).should eq([0.03, 0.5, 0.5])
      end

      it "moves every tier above a threshold it sets alone" do
        CrystalLLM.config.price "tiered", provider: :openrouter, text_tokens: {long_context_threshold: 1_000_000}

        ConfigurationPriceSpec.rates(ConfigurationPriceSpec.tiered).should eq([0.03, 0.03, 0.1])
      end
    end

    it "prices text tokens in a batch" do
      ConfigurationPriceSpec.price(text_tokens: {batch: {input_per_million: 0.05, output_per_million: 0.3}})

      cost = ConfigurationPriceSpec.cost(model.call, tier: :batch, input: 1_000_000, output: 1_000_000)
      {cost.input, cost.output}.should eq({0.05, 0.3})
      ConfigurationPriceSpec.cost(model.call, input: 1_000).input.should eq(0.0002)
    end

    it "prices image tokens" do
      ConfigurationPriceSpec.price(images: {standard: {input_per_million: 8, output_per_million: 30}})

      cost = ConfigurationPriceSpec.cost(model.call, category: :images, input: 200_000, output: 1_000_000,
        input_details: {"text_tokens" => 100_000, "image_tokens" => 100_000})
      cost.input.not_nil!.should be_close(0.82, 1e-9)
      cost.output.should eq(30)
      text = ConfigurationPriceSpec.cost(model.call, input: 100_000, output: 1_000_000)
      {text.input, text.output}.should eq({0.02, 1.2})
    end

    it "prices audio tokens" do
      ConfigurationPriceSpec.price(audio_tokens: {standard: {input_per_million: 10, output_per_million: 20}})

      cost = ConfigurationPriceSpec.cost(model.call, category: :audio_tokens, input: 1_000_000, output: 1_000_000)
      {cost.input, cost.output}.should eq({10, 20})
    end

    it "prices embeddings" do
      ConfigurationPriceSpec.price(embeddings: {standard: {input_per_million: 0.02}})

      ConfigurationPriceSpec.cost(model.call, category: :embeddings, input: 1_000_000).input.should eq(0.02)
    end

    it "prices characters, seconds of audio, and search units" do
      ConfigurationPriceSpec.price(characters: {standard: {input_per_million: 15}},
        audio_seconds: {standard: {input_per_million: 100}}, search_units: {standard: {input_per_million: 2000}})

      cost = ConfigurationPriceSpec.cost(model.call, characters: 1_000_000, audio_seconds: 1_000_000,
        search_units: 1_000_000)
      {cost.characters, cost.audio_seconds, cost.search_units}.should eq({15, 100, 2000})
    end

    it "prices search units in a batch" do
      ConfigurationPriceSpec.price(search_units: {standard: {input_per_million: 2000},
                                                  batch:    {input_per_million: 1000}})

      ConfigurationPriceSpec.cost(model.call, tier: :batch, search_units: 1_000_000).search_units.should eq(1000)
    end
  end

  describe "a model priced for text and audio" do
    it "prices audio tokens at the audio prices when the text prices change" do
      ConfigurationPriceSpec.price(text_tokens: {standard: {input_per_million: 4, output_per_million: 24}})

      cost = ConfigurationPriceSpec.cost(ConfigurationPriceSpec.speaking_model, category: :audio_tokens,
        input: 1_000_000, output: 1_000_000)
      {cost.input, cost.output}.should eq({32, 64})
    end

    it "prices text tokens at the text prices when the audio prices change" do
      ConfigurationPriceSpec.price(audio_tokens: {standard: {input_per_million: 30, output_per_million: 60}})

      speaking = ConfigurationPriceSpec.speaking_model
      cost = ConfigurationPriceSpec.cost(speaking, input: 1_000_000, output: 1_000_000)
      {cost.input, cost.output}.should eq({0.2, 1.2})
      ConfigurationPriceSpec.cost(speaking, category: :audio_tokens, input: 1_000_000).input.should eq(30)
    end
  end

  it "reaches a model that was loaded before" do
    registered = CrystalLLM.models.find("gpt-5.6-luna", provider: :azure)
    listed = registered.price(:input).not_nil!

    CrystalLLM.config.price "gpt-5.6-luna", provider: :azure, text_tokens: {standard: {input_per_million: listed * 2}}

    registered.price(:input).should eq(listed * 2)
    CrystalLLM.models.find("gpt-5.6-luna", provider: :azure).price(:input).should eq(listed * 2)
  end

  it "declares prices without loading the registry" do
    CrystalLLM::Models.spec_loaded?.should be_false

    CrystalLLM.config.price "gpt-5.6-luna", provider: :azure, text_tokens: {standard: {input_per_million: 0.24}}

    CrystalLLM::Models.spec_loaded?.should be_false
  end

  it "adds the prices of a later call to the earlier ones, and the later call wins" do
    CrystalLLM.config.price "gpt-5.6-luna", provider: :azure, text_tokens: {standard: {input_per_million: 0.24, output_per_million: 1.44}}
    CrystalLLM.config.price "gpt-5.6-luna", provider: "azure", text_tokens: {standard: {output_per_million: 1.5}}

    luna = model.call
    [luna.price(:input), luna.price(:output)].should eq([0.24, 1.5])
  end

  it "prices one model on one provider" do
    CrystalLLM.config.price "gpt-5.6-luna", provider: :azure, text_tokens: {standard: {input_per_million: 0.24}}

    ConfigurationPriceSpec.priced_model("gpt-5.6-luna", "openai").price(:input).should eq(0.2)
    ConfigurationPriceSpec.priced_model("gpt-5.6-terra").price(:input).should eq(0.2)
  end

  it "prices a model on a provider CrystalLLM does not know" do
    CrystalLLM.config.price "house-model", provider: :house, text_tokens: {standard: {input_per_million: 1}}
    CrystalLLM.config.price "other-model", provider: :house, text_tokens: {standard: {input_per_million: 2, output_per_million: 3}}

    house = ConfigurationPriceSpec.priced_model("house-model", "house")
    %i[input output].map { |kind| house.price(kind) }.should eq([1, 1.2])
  end

  describe "under an alias" do
    it "prices the model the alias names" do
      CrystalLLM.config.price "claude-haiku-4-5", provider: :anthropic, text_tokens: {standard: {input_per_million: 9}}

      haiku = ConfigurationPriceSpec.haiku
      haiku.id.should eq("claude-haiku-4-5-20251001")
      haiku.price(:input).should eq(9)
    end

    it "gives way to prices under the id itself" do
      CrystalLLM.config.price "claude-haiku-4-5-20251001", provider: :anthropic, text_tokens: {standard: {input_per_million: 8}}
      CrystalLLM.config.price "claude-haiku-4-5", provider: :anthropic, text_tokens: {standard: {input_per_million: 9, output_per_million: 7}}

      haiku = ConfigurationPriceSpec.haiku
      [haiku.price(:input), haiku.price(:output)].should eq([8, 7])
    end

    it "prices the provider it names only" do
      CrystalLLM.config.price "claude-haiku-4-5", provider: :azure, text_tokens: {standard: {input_per_million: 9}}
      haiku = ConfigurationPriceSpec.haiku
      listed = haiku.registry_pricing.text_tokens.input

      haiku.price(:input).should eq(listed)
    end
  end

  describe "under an id the provider stores under another one" do
    before_each { CrystalLLM.config.bedrock_region = "us-east-1" }

    it "prices the model lookup resolves an alias to" do
      CrystalLLM.config.price "claude-haiku-4-5", provider: :bedrock, text_tokens: {standard: {input_per_million: 9}}

      profile = ConfigurationPriceSpec.profile
      profile.id.should eq("us.anthropic.claude-haiku-4-5-20251001-v1:0")
      profile.price(:input).should eq(9)
    end

    it "prices the model lookup resolves an id to" do
      CrystalLLM.config.price "anthropic.claude-haiku-4-5-20251001-v1:0", provider: :bedrock, text_tokens: {standard: {input_per_million: 9}}

      ConfigurationPriceSpec.profile.price(:input).should eq(9)
    end

    it "follows a region set after the model was last read" do
      CrystalLLM.config.price "anthropic.claude-haiku-4-5-20251001-v1:0", provider: :bedrock, text_tokens: {standard: {input_per_million: 9}}
      profile = ConfigurationPriceSpec.profile
      listed = profile.registry_pricing.text_tokens.input
      CrystalLLM.config.bedrock_region = "eu-west-1"
      elsewhere = profile.price(:input)

      CrystalLLM.config.bedrock_region = "us-east-1"

      [elsewhere, profile.price(:input)].should eq([listed, 9])
    end

    it "leaves a model with another id at its registry price" do
      CrystalLLM.config.price "claude-haiku-5-5", provider: :bedrock, text_tokens: {standard: {input_per_million: 9}}

      profile = ConfigurationPriceSpec.profile
      profile.price(:input).should eq(profile.registry_pricing.text_tokens.input)
    end
  end

  it "prices a model the registry does not list" do
    CrystalLLM.config.price "house-model", provider: :azure, text_tokens: {standard: {input_per_million: 1}}

    CrystalLLM::Model.default("house-model", "azure").price(:input).should eq(1)
  end

  it "follows a price set after the model was last read" do
    luna = model.call
    CrystalLLM.config.price "gpt-5.6-luna", provider: :azure, text_tokens: {standard: {input_per_million: 0.24}}
    luna.pricing

    CrystalLLM.config.price "gpt-5.6-luna", provider: :azure, text_tokens: {standard: {input_per_million: 0.3}}

    luna.price(:input).should eq(0.3)
  end

  it "follows the prices of another global configuration" do
    luna = model.call
    CrystalLLM.config.price "gpt-5.6-luna", provider: :azure, text_tokens: {standard: {input_per_million: 0.24}}
    luna.pricing
    revision = CrystalLLM.config.revision
    other = CrystalLLM::Configuration.new
    (revision - other.revision - 1).times { other.request_timeout = 1 }
    other.price "gpt-5.6-luna", provider: :azure, text_tokens: {standard: {input_per_million: 0.3}}
    CrystalLLM.spec_config = other

    other.revision.should eq(revision)
    luna.price(:input).should eq(0.3)
  end

  it "builds the pricing of a model once per state of the configuration" do
    luna = model.call
    CrystalLLM.config.price "gpt-5.6-luna", provider: :azure, text_tokens: {standard: {input_per_million: 0.24}}
    other = ConfigurationPriceSpec.priced_model("gpt-5.6-terra")

    luna.pricing.should be(luna.pricing)
    other.pricing.should be(other.registry_pricing)
  end

  it "reads the registry pricing as it is while no price is set" do
    luna = model.call
    luna.pricing.should be(luna.registry_pricing)
  end

  it "keeps the registry prices in what a registry store writes" do
    CrystalLLM.config.price "gpt-5.6-luna", provider: :azure, text_tokens: {standard: {input_per_million: 0.24}}

    model.call.to_h["pricing"]["text_tokens"]["standard"]["input_per_million"].should eq(0.2)
  end

  describe "a thinking price" do
    it "follows a new output price when it was the output price" do
      CrystalLLM.config.price "gpt-5.6-luna", provider: :azure, text_tokens: {standard: {output_per_million: 1.44}}

      ConfigurationPriceSpec.thinking_model(1.2).pricing.text_tokens.reasoning_output.should eq(1.44)
    end

    it "stays when the model prices thinking apart" do
      CrystalLLM.config.price "gpt-5.6-luna", provider: :azure, text_tokens: {standard: {output_per_million: 1.44}}

      ConfigurationPriceSpec.thinking_model(3.0).pricing.text_tokens.reasoning_output.should eq(3)
    end

    it "stays when the output price does not change" do
      CrystalLLM.config.price "gpt-5.6-luna", provider: :azure, text_tokens: {standard: {input_per_million: 0.24}}

      ConfigurationPriceSpec.thinking_model(1.2).pricing.text_tokens.reasoning_output.should eq(1.2)
    end

    it "stays absent on a model without one" do
      CrystalLLM.config.price "gpt-5.6-luna", provider: :azure, text_tokens: {standard: {output_per_million: 1.44}}

      model.call.pricing.text_tokens.reasoning_output.should be_nil
    end
  end

  describe "a thinking price set or tiered" do
    it "takes a price of its own over the output price" do
      ConfigurationPriceSpec.price(text_tokens: {standard: {output_per_million: 1.44, reasoning_output_per_million: 2}})

      ConfigurationPriceSpec.thinking_model(1.2).pricing.text_tokens.reasoning_output.should eq(2)
    end

    it "follows a new output price in a long-context tier" do
      tiered = CrystalLLM::Model.build(id: "gpt-5.6-luna", name: "Luna", provider: "azure",
        pricing: json_hash(%({"text_tokens": {"standard": #{ConfigurationPriceSpec::STANDARD},
          "long_context": {"output_per_million": 1.8, "reasoning_output_per_million": 1.8},
          "long_context_threshold": 272000}})))

      ConfigurationPriceSpec.price(text_tokens: {long_context:           {output_per_million: 2},
                                                 long_context_threshold: 272_000})

      tiered.pricing.text_tokens.long_context.not_nil!.reasoning_output_per_million.should eq(2)
    end
  end

  describe "a deployment" do
    before_each { CrystalLLM.config.azure_deployments = {"invoice-reader" => "gpt-5.6-luna"} }

    it "costs what its model costs" do
      CrystalLLM.config.price "gpt-5.6-luna", provider: :azure, text_tokens: {standard: {input_per_million: 0.24}}

      ConfigurationPriceSpec.priced_model("invoice-reader").price(:input).should eq(0.24)
    end

    it "takes prices of its own over the prices of its model" do
      CrystalLLM.config.price "gpt-5.6-luna", provider: :azure, text_tokens: {standard: {input_per_million: 0.24, output_per_million: 1.44}}
      CrystalLLM.config.price "invoice-reader", provider: :azure, text_tokens: {standard: {input_per_million: 0.3}}

      deployment = ConfigurationPriceSpec.priced_model("invoice-reader")
      %i[input output].map { |kind| deployment.price(kind) }.should eq([0.3, 1.44])
    end

    it "costs what the model it deploys now costs" do
      CrystalLLM.config.price "gpt-5.6-luna", provider: :azure, text_tokens: {standard: {input_per_million: 0.24}}
      deployment = ConfigurationPriceSpec.priced_model("invoice-reader")
      deployment.pricing

      CrystalLLM.config.price "gpt-5.6-terra", provider: :azure, text_tokens: {standard: {output_per_million: 1.5}}
      deployment.pricing
      CrystalLLM.config.azure_deployments = {"invoice-reader" => "gpt-5.6-terra"}

      %i[input output].map { |kind| deployment.price(kind) }.should eq([0.2, 1.5])
    end

    it "costs what its model costs when a context declares it" do
      context = CrystalLLM.context { |config| config.azure_deployments = {"ledger-reader" => "gpt-5.6-luna"} }
      listed = CrystalLLM.models.find("gpt-5.6-luna", provider: :azure).price(:input).not_nil!
      CrystalLLM.config.price "gpt-5.6-luna", provider: :azure, text_tokens: {standard: {input_per_million: listed * 2}}

      deployment = CrystalLLM.models.find("ledger-reader", provider: :azure, config: context.config)

      deployment.id.should eq("ledger-reader")
      deployment.price(:input).should eq(listed * 2)
    end
  end

  describe "invalid prices" do
    it "raises on flat prices, and names their form in Model#pricing" do
      expect_raises(ArgumentError, "Prices take the shape of Model#pricing: pass text_tokens: {standard: " \
                                   "{input_per_million: 0.24, output_per_million: 1.44}}, characters: " \
                                   "{standard: {input_per_million: 15}} in place of input: 0.24, " \
                                   "output: 1.44, characters: 15") do
        ConfigurationPriceSpec.price(input: 0.24, output: 1.44, characters: 15)
      end
    end

    it "raises on a flat unit price, and names its form in Model#pricing" do
      expect_raises(ArgumentError, "Prices take the shape of Model#pricing: pass search_units: {standard: " \
                                   "{input_per_million: 2000}} in place of search_units: 2000") do
        ConfigurationPriceSpec.price(search_units: 2000)
      end
    end

    it "raises on a flat cache price, and names its form in Model#pricing" do
      expect_raises(ArgumentError, "pass text_tokens: {standard: {cache_read_input_per_million: 0.03, " \
                                   "cache_write_input_per_million: 0.3}} in place") do
        ConfigurationPriceSpec.price(cache_read: 0.03, cache_write: 0.3)
      end
    end

    it "raises on a category it does not know, and names the ones it does" do
      expect_raises(ArgumentError, "Unknown price category: video. Valid price categories: text_tokens, " \
                                   "images, audio_tokens, embeddings, characters, audio_seconds, search_units") do
        ConfigurationPriceSpec.price(video: {standard: {input_per_million: 1}})
      end
    end

    it "raises on a tier a category does not take, and names the ones it does" do
      expect_raises(ArgumentError, "Unknown text_tokens key: input. Valid text_tokens keys: standard, batch, " \
                                   "long_context, long_context_threshold") do
        ConfigurationPriceSpec.price(text_tokens: {input: 1})
      end
      expect_raises(ArgumentError, "Unknown images key: batch. Valid images keys: standard") do
        ConfigurationPriceSpec.price(images: {batch: {input_per_million: 1}})
      end
    end

    it "raises on a price a tier does not take, and names the ones it does" do
      expect_raises(ArgumentError, "Unknown audio_tokens standard price: cache_read_input_per_million. " \
                                   "Valid audio_tokens standard prices: input_per_million, output_per_million") do
        ConfigurationPriceSpec.price(audio_tokens: {standard: {input_per_million: 1, cache_read_input_per_million: 1}})
      end
      expect_raises(ArgumentError, "Unknown text_tokens batch price: input. Valid text_tokens batch prices: " \
                                   "input_per_million, output_per_million, cache_read_input_per_million, " \
                                   "cache_write_input_per_million, reasoning_output_per_million") do
        ConfigurationPriceSpec.price(text_tokens: {batch: {input: 1}})
      end
    end

    it "raises on a category or tier that is not a Hash" do
      expect_raises(ArgumentError, "The images prices must be a Hash of standard, got 40") do
        ConfigurationPriceSpec.price(images: 40)
      end
      expect_raises(ArgumentError, /\AThe text_tokens long_context prices must be a Hash of input_per_million, /) do
        ConfigurationPriceSpec.price(text_tokens: {long_context: 4, long_context_threshold: 1})
      end
    end

    it "raises without a price" do
      expect_raises(ArgumentError, /\ANo price given\. Valid price categories: text_tokens, /) do
        CrystalLLM.config.price "gpt-5.6-luna", provider: :azure
      end
      expect_raises(ArgumentError, /\ANo price given\. Valid text_tokens keys: standard, /) do
        ConfigurationPriceSpec.price(text_tokens: {} of String => Int32)
      end
      expect_raises(ArgumentError, /\ANo price given\. Valid text_tokens standard prices: input_per_million, /) do
        ConfigurationPriceSpec.price(text_tokens: {standard: {} of String => Int32})
      end
    end

    it "raises on a price that is not a number, and sets nothing" do
      expect_raises(ArgumentError, %(The text_tokens standard output_per_million must be a number, got "1.44")) do
        ConfigurationPriceSpec.price(text_tokens: {standard: {input_per_million: 0.24, output_per_million: "1.44"}})
      end
      expect_raises(ArgumentError, "The text_tokens batch input_per_million must be a number, got nil") do
        ConfigurationPriceSpec.price(text_tokens: {batch: {input_per_million: nil}})
      end
      [Float64::NAN, Float64::INFINITY, -Float64::INFINITY].each do |invalid|
        expect_raises(ArgumentError,
          "The text_tokens standard input_per_million must be a number, got #{invalid.inspect}") do
          ConfigurationPriceSpec.price(text_tokens: {standard: {input_per_million: invalid}})
        end
      end
      model.call.price(:input).should eq(0.2)
    end

    it "raises on a negative price, and allows zero" do
      expect_raises(ArgumentError, "The text_tokens standard input_per_million must not be negative, got -0.5") do
        ConfigurationPriceSpec.price(text_tokens: {standard: {input_per_million: -0.5}})
      end
      model.call.price(:input).should eq(0.2)

      ConfigurationPriceSpec.price(text_tokens: {standard: {input_per_million: 0}})
      model.call.price(:input).should eq(0)
    end

    it "raises on long-context prices without their threshold" do
      expect_raises(ArgumentError, "Give text_tokens long_context_threshold with long_context: " \
                                   "the prompt size in tokens above which its prices apply") do
        ConfigurationPriceSpec.price(text_tokens: {long_context: {input_per_million: 4}})
      end
    end

    it "raises on a threshold that is not a positive Integer" do
      [0, 2.5, "200000"].each do |threshold|
        expect_raises(ArgumentError, "The text_tokens long_context_threshold must be a positive Integer of " \
                                     "tokens, got #{threshold.inspect}") do
          ConfigurationPriceSpec.price(text_tokens: {long_context_threshold: threshold})
        end
      end
    end

    it "sets a threshold on its own" do
      ConfigurationPriceSpec.price(text_tokens: {long_context_threshold: 1_000_000})

      ConfigurationPriceSpec.cost(model.call, input: 500_000).input.should eq(0.1)
    end
  end

  it "raises on a context, whose costs could not all follow it" do
    expect_raises(CrystalLLM::ConfigurationError, /Set prices in CrystalLLM\.configure/) do
      CrystalLLM.context { |config| config.price "gpt-5.6-luna", provider: :azure, text_tokens: {standard: {input_per_million: 0.24}} }
    end
  end

  it "reaches the costs of a context" do
    CrystalLLM.config.price "gpt-5.6-luna", provider: :azure, text_tokens: {standard: {input_per_million: 0.24}}
    context = CrystalLLM.context

    context.config.prices.should be(CrystalLLM.config.prices)
    model.call.price(:input).should eq(0.24)
  end
end
