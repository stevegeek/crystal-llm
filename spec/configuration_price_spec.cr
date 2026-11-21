require "./spec_helper"

# ported from spec/ruby_llm/configuration_price_spec.rb @ ruby_llm 2.2.3
# Not ported: none. The two "raises on/without a price" examples overlap
# spec/configuration_spec.cr ("rejects unknown and missing prices"), which
# checks only message prefixes; they are kept here for the full messages.
# The lookups run against the bundled models.json and aliases.json, with the
# Azure, Anthropic, and Bedrock providers registered under their slugs.
# "declares prices without loading the registry" and "follows the prices of
# another global configuration" stand in for rspec's `allow(...).to receive`
# with spec-only readers of the registry instance and the global
# configuration; "reads the registry pricing as it is while no price is set"
# checks the pricing is the registry's own object (no spy on
# Provider.resolve).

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

  def self.cost(model : CrystalLLM::Model, tier : Symbol = :standard, **tokens) : CrystalLLM::Cost
    CrystalLLM::Cost.new(tokens: CrystalLLM::Tokens.new(**tokens), model: model, tier: tier)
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
    CrystalLLM.config.price "gpt-5.6-luna", provider: :azure, input: 0.24, output: 1.44

    expected = ConfigurationPriceSpec.standard.merge({"input_per_million"  => JSON::Any.new(0.24),
                                                      "output_per_million" => JSON::Any.new(1.44)})
    model.call.pricing.text_tokens.standard.not_nil!.to_h.should eq(expected)
  end

  it "sets every token price" do
    CrystalLLM.config.price "gpt-5.6-luna", provider: :azure, input: 1, output: 2, cache_read: 3, cache_write: 4

    luna = model.call
    %i[input output cache_read cache_write].map { |kind| luna.price(kind) }.should eq([1, 2, 3, 4])
  end

  it "prices a model the registry has no price for" do
    reranker = CrystalLLM::Model.build(id: "Cohere-rerank-v4.0-fast", name: "Rerank", provider: "azure")

    CrystalLLM.config.price "Cohere-rerank-v4.0-fast", provider: :azure, input: 0.024

    ConfigurationPriceSpec.cost(reranker, input: 1_000_000).total.should eq(0.024)
  end

  it "sets the prices of characters, seconds of audio, and search units" do
    CrystalLLM.config.price "gpt-5.6-luna", provider: :azure, characters: 15, audio_seconds: 100, search_units: 2000

    cost = ConfigurationPriceSpec.cost(model.call, characters: 1_000_000, audio_seconds: 1_000_000,
      search_units: 1_000_000)
    {cost.characters, cost.audio_seconds, cost.search_units}.should eq({15, 100, 2000})
  end

  it "reaches every cost of the model" do
    CrystalLLM.config.price "gpt-5.6-luna", provider: :azure, input: 0.24, output: 1.44

    model.call.cost_for(CrystalLLM::Tokens.new(input: 100_000, output: 100_000)).total.not_nil!
      .should be_close(0.168, 1e-9)
  end

  it "keeps the batch and long-context rates of the registry" do
    CrystalLLM.config.price "gpt-5.6-luna", provider: :azure, input: 0.24

    ConfigurationPriceSpec.cost(model.call, tier: :batch, input: 1_000_000).input.should eq(0.1)
    ConfigurationPriceSpec.cost(model.call, input: 1_000_000).input.should eq(0.4)
  end

  it "reaches a model that was loaded before" do
    registered = CrystalLLM.models.find("gpt-5.6-luna", provider: :azure)
    listed = registered.price(:input).not_nil!

    CrystalLLM.config.price "gpt-5.6-luna", provider: :azure, input: listed * 2

    registered.price(:input).should eq(listed * 2)
    CrystalLLM.models.find("gpt-5.6-luna", provider: :azure).price(:input).should eq(listed * 2)
  end

  it "declares prices without loading the registry" do
    CrystalLLM::Models.spec_loaded?.should be_false

    CrystalLLM.config.price "gpt-5.6-luna", provider: :azure, input: 0.24

    CrystalLLM::Models.spec_loaded?.should be_false
  end

  it "adds the prices of a later call to the earlier ones, and the later call wins" do
    CrystalLLM.config.price "gpt-5.6-luna", provider: :azure, input: 0.24, output: 1.44
    CrystalLLM.config.price "gpt-5.6-luna", provider: "azure", output: 1.5

    luna = model.call
    [luna.price(:input), luna.price(:output)].should eq([0.24, 1.5])
  end

  it "prices one model on one provider" do
    CrystalLLM.config.price "gpt-5.6-luna", provider: :azure, input: 0.24

    ConfigurationPriceSpec.priced_model("gpt-5.6-luna", "openai").price(:input).should eq(0.2)
    ConfigurationPriceSpec.priced_model("gpt-5.6-terra").price(:input).should eq(0.2)
  end

  it "prices a model on a provider CrystalLLM does not know" do
    CrystalLLM.config.price "house-model", provider: :house, input: 1
    CrystalLLM.config.price "other-model", provider: :house, input: 2, output: 3

    house = ConfigurationPriceSpec.priced_model("house-model", "house")
    %i[input output].map { |kind| house.price(kind) }.should eq([1, 1.2])
  end

  describe "under an alias" do
    it "prices the model the alias names" do
      CrystalLLM.config.price "claude-haiku-4-5", provider: :anthropic, input: 9

      haiku = ConfigurationPriceSpec.haiku
      haiku.id.should eq("claude-haiku-4-5-20251001")
      haiku.price(:input).should eq(9)
    end

    it "gives way to prices under the id itself" do
      CrystalLLM.config.price "claude-haiku-4-5-20251001", provider: :anthropic, input: 8
      CrystalLLM.config.price "claude-haiku-4-5", provider: :anthropic, input: 9, output: 7

      haiku = ConfigurationPriceSpec.haiku
      [haiku.price(:input), haiku.price(:output)].should eq([8, 7])
    end

    it "prices the provider it names only" do
      CrystalLLM.config.price "claude-haiku-4-5", provider: :azure, input: 9
      haiku = ConfigurationPriceSpec.haiku
      listed = haiku.registry_pricing.text_tokens.input

      haiku.price(:input).should eq(listed)
    end
  end

  describe "under an id the provider stores under another one" do
    before_each { CrystalLLM.config.bedrock_region = "us-east-1" }

    it "prices the model lookup resolves an alias to" do
      CrystalLLM.config.price "claude-haiku-4-5", provider: :bedrock, input: 9

      profile = ConfigurationPriceSpec.profile
      profile.id.should eq("us.anthropic.claude-haiku-4-5-20251001-v1:0")
      profile.price(:input).should eq(9)
    end

    it "prices the model lookup resolves an id to" do
      CrystalLLM.config.price "anthropic.claude-haiku-4-5-20251001-v1:0", provider: :bedrock, input: 9

      ConfigurationPriceSpec.profile.price(:input).should eq(9)
    end

    it "follows a region set after the model was last read" do
      CrystalLLM.config.price "anthropic.claude-haiku-4-5-20251001-v1:0", provider: :bedrock, input: 9
      profile = ConfigurationPriceSpec.profile
      listed = profile.registry_pricing.text_tokens.input
      CrystalLLM.config.bedrock_region = "eu-west-1"
      elsewhere = profile.price(:input)

      CrystalLLM.config.bedrock_region = "us-east-1"

      [elsewhere, profile.price(:input)].should eq([listed, 9])
    end

    it "leaves a model with another id at its registry price" do
      CrystalLLM.config.price "claude-haiku-5-5", provider: :bedrock, input: 9

      profile = ConfigurationPriceSpec.profile
      profile.price(:input).should eq(profile.registry_pricing.text_tokens.input)
    end
  end

  it "prices a model the registry does not list" do
    CrystalLLM.config.price "house-model", provider: :azure, input: 1

    CrystalLLM::Model.default("house-model", "azure").price(:input).should eq(1)
  end

  it "follows a price set after the model was last read" do
    luna = model.call
    CrystalLLM.config.price "gpt-5.6-luna", provider: :azure, input: 0.24
    luna.pricing

    CrystalLLM.config.price "gpt-5.6-luna", provider: :azure, input: 0.3

    luna.price(:input).should eq(0.3)
  end

  it "follows the prices of another global configuration" do
    luna = model.call
    CrystalLLM.config.price "gpt-5.6-luna", provider: :azure, input: 0.24
    luna.pricing
    revision = CrystalLLM.config.revision
    other = CrystalLLM::Configuration.new
    (revision - other.revision - 1).times { other.request_timeout = 1 }
    other.price "gpt-5.6-luna", provider: :azure, input: 0.3
    CrystalLLM.spec_config = other

    other.revision.should eq(revision)
    luna.price(:input).should eq(0.3)
  end

  it "builds the pricing of a model once per state of the configuration" do
    luna = model.call
    CrystalLLM.config.price "gpt-5.6-luna", provider: :azure, input: 0.24
    other = ConfigurationPriceSpec.priced_model("gpt-5.6-terra")

    luna.pricing.should be(luna.pricing)
    other.pricing.should be(other.registry_pricing)
  end

  it "reads the registry pricing as it is while no price is set" do
    luna = model.call
    luna.pricing.should be(luna.registry_pricing)
  end

  it "keeps the registry prices in what a registry store writes" do
    CrystalLLM.config.price "gpt-5.6-luna", provider: :azure, input: 0.24

    model.call.to_h["pricing"]["text_tokens"]["standard"]["input_per_million"].should eq(0.2)
  end

  describe "a thinking price" do
    it "follows a new output price when it was the output price" do
      CrystalLLM.config.price "gpt-5.6-luna", provider: :azure, output: 1.44

      ConfigurationPriceSpec.thinking_model(1.2).pricing.text_tokens.reasoning_output.should eq(1.44)
    end

    it "stays when the model prices thinking apart" do
      CrystalLLM.config.price "gpt-5.6-luna", provider: :azure, output: 1.44

      ConfigurationPriceSpec.thinking_model(3.0).pricing.text_tokens.reasoning_output.should eq(3)
    end

    it "stays when the output price does not change" do
      CrystalLLM.config.price "gpt-5.6-luna", provider: :azure, input: 0.24

      ConfigurationPriceSpec.thinking_model(1.2).pricing.text_tokens.reasoning_output.should eq(1.2)
    end

    it "stays absent on a model without one" do
      CrystalLLM.config.price "gpt-5.6-luna", provider: :azure, output: 1.44

      model.call.pricing.text_tokens.reasoning_output.should be_nil
    end
  end

  describe "a deployment" do
    before_each { CrystalLLM.config.azure_deployments = {"invoice-reader" => "gpt-5.6-luna"} }

    it "costs what its model costs" do
      CrystalLLM.config.price "gpt-5.6-luna", provider: :azure, input: 0.24

      ConfigurationPriceSpec.priced_model("invoice-reader").price(:input).should eq(0.24)
    end

    it "takes prices of its own over the prices of its model" do
      CrystalLLM.config.price "gpt-5.6-luna", provider: :azure, input: 0.24, output: 1.44
      CrystalLLM.config.price "invoice-reader", provider: :azure, input: 0.3

      deployment = ConfigurationPriceSpec.priced_model("invoice-reader")
      %i[input output].map { |kind| deployment.price(kind) }.should eq([0.3, 1.44])
    end

    it "costs what the model it deploys now costs" do
      CrystalLLM.config.price "gpt-5.6-luna", provider: :azure, input: 0.24
      deployment = ConfigurationPriceSpec.priced_model("invoice-reader")
      deployment.pricing

      CrystalLLM.config.price "gpt-5.6-terra", provider: :azure, output: 1.5
      deployment.pricing
      CrystalLLM.config.azure_deployments = {"invoice-reader" => "gpt-5.6-terra"}

      %i[input output].map { |kind| deployment.price(kind) }.should eq([0.2, 1.5])
    end

    it "costs what its model costs when a context declares it" do
      context = CrystalLLM.context { |config| config.azure_deployments = {"ledger-reader" => "gpt-5.6-luna"} }
      listed = CrystalLLM.models.find("gpt-5.6-luna", provider: :azure).price(:input).not_nil!
      CrystalLLM.config.price "gpt-5.6-luna", provider: :azure, input: listed * 2

      deployment = CrystalLLM.models.find("ledger-reader", provider: :azure, config: context.config)

      deployment.id.should eq("ledger-reader")
      deployment.price(:input).should eq(listed * 2)
    end
  end

  it "raises on a price it does not know, and names the ones it does" do
    expect_raises(ArgumentError, "Unknown price: inptu. Valid prices: input, output, cache_read, " \
                                 "cache_write, characters, audio_seconds, search_units") do
      CrystalLLM.config.price "gpt-5.6-luna", provider: :azure, inptu: 1, output: 2
    end
  end

  it "raises without a price" do
    expect_raises(ArgumentError, /\ANo price given\. Valid prices: input, /) do
      CrystalLLM.config.price "gpt-5.6-luna", provider: :azure
    end
  end

  it "raises on a price that is not a number, and sets nothing" do
    expect_raises(ArgumentError, %(The output price must be a number, got "1.44")) do
      CrystalLLM.config.price "gpt-5.6-luna", provider: :azure, input: 0.24, output: "1.44"
    end
    model.call.price(:input).should eq(0.2)
  end

  it "raises on a context, whose costs could not all follow it" do
    expect_raises(CrystalLLM::ConfigurationError, /Set prices in CrystalLLM\.configure/) do
      CrystalLLM.context { |config| config.price "gpt-5.6-luna", provider: :azure, input: 0.24 }
    end
  end

  it "reaches the costs of a context" do
    CrystalLLM.config.price "gpt-5.6-luna", provider: :azure, input: 0.24
    context = CrystalLLM.context

    context.config.prices.should be(CrystalLLM.config.prices)
    model.call.price(:input).should eq(0.24)
  end
end
