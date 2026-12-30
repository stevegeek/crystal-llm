# ported from spec/ruby_llm/models/lookup_spec.rb @ ruby_llm 2.3.0.

require "../spec_helper"
require "../support/fake_providers"

# Maps "claude-fast" to a region-prefixed registry id, as Bedrock does.
private class SpecRegistryIdProvider < CrystalLLM::Provider
  def self.resolve_registry_id(model_id : String, models : CrystalLLM::Models,
                               config : CrystalLLM::Configuration? = nil) : String
    prefixed = "eu.#{model_id}"
    models.all_including_unlisted.any? { |model| model.id == prefixed } ? prefixed : model_id
  end
end

# Serves deployments: "prod" runs "gpt-5", "stale" runs a model nobody lists.
private class SpecDeploymentProvider < CrystalLLM::Provider
  def self.deployed_model_id(model_id : String, config : CrystalLLM::Configuration? = nil) : String?
    {"prod" => "gpt-5", "stale" => "gone-model"}[model_id]?
  end
end

# Aliases an example sets, where ruby_llm stubs `Aliases.aliases`.
class CrystalLLM::Models::Aliases
  def self.spec_with(aliases : Hash(String, Hash(String, String)), &) : Nil
    @@aliases = aliases
    yield
  ensure
    reload
  end
end

private class LookupSpecStore < CrystalLLM::Models::Registry::Store
  def initialize(@models : Array(CrystalLLM::Model))
  end

  def read : Array(CrystalLLM::Model)
    @models
  end

  def write(models : CrystalLLM::Models) : Nil
  end
end

# A model whose id is slow to read, so a fiber can load other models while an
# index is built from it.
private class LookupSpecSlowModel < CrystalLLM::Model
  getter started = Channel(Nil).new(10)
  getter resume = Channel(Nil).new

  def id : String
    @started.send(nil)
    @resume.receive?
    super
  end
end

# A published catalog without models.
private class LookupSpecPublished < CrystalLLM::Models::Registry::PublishedSource
  def fetch(*, etag : String? = nil) : Result
    Result.new([] of CrystalLLM::Model, nil, false)
  end
end

# What fetching every catalog returns, where ruby_llm stubs it.
class CrystalLLM::Models
  @@spec_merged : Array(Model)? = nil

  def self.spec_with_merged(models : Array(Model), &) : Nil
    @@spec_merged = models
    yield
  ensure
    @@spec_merged = nil
  end

  def self.fetch_merged_models(*, remote_only : Bool = false) : Array(Model)
    @@spec_merged || previous_def
  end
end

private def alias_for(provider : String) : {String, String}
  name, providers = CrystalLLM::Models::Aliases.aliases.find! { |_, map| map.has_key?(provider) && map.size > 1 }
  {name, providers[provider]}
end

describe CrystalLLM::Models::Lookup do
  describe "without a provider" do
    it "prefers the first-party provider when an aggregator serves the same name" do
      models = CrystalLLM::Models.new([registry_model("shared", "openrouter"), registry_model("shared", "openai")])
      models.find("shared").provider.should eq("openai")
    end

    it "puts providers it has no preference for last" do
      models = CrystalLLM::Models.new([registry_model("shared", "newcomer"), registry_model("shared", "gpustack")])
      models.find("shared").provider.should eq("gpustack")
    end

    it "prefers a listed model over an unlisted one" do
      models = CrystalLLM::Models.new([
        registry_model("shared", "openai", %({"unlisted_at": "2026-01-01 00:00:00 UTC"})),
        registry_model("shared", "openrouter"),
      ])
      models.find("shared").provider.should eq("openrouter")
    end

    it "finds a bare alias when the registry contains only its later provider target" do
      target = registry_model("anthropic/claude-haiku-4.5", "openrouter")

      CrystalLLM::Models.new([target]).find("claude-haiku-4-5").should be(target)
    end

    it "preserves catalog order for duplicate ids from the same provider" do
      first = registry_model("shared", "openai", %({"family": "first"}))
      models = CrystalLLM::Models.new([first, registry_model("shared", "openai", %({"family": "second"}))])
      models.find("shared").should be(first)
    end

    it "resolves an alias to the providers the alias names" do
      name, id = alias_for("anthropic")
      models = CrystalLLM::Models.new([registry_model(id, "anthropic"), registry_model(id, "unrelated")])

      models.find(name).provider.should eq("anthropic")
      models.find(name).id.should eq(id)
    end

    it "raises ModelNotFoundError with refresh guidance for unknown models" do
      message = %(Unknown model: "nope". If the model exists at the provider, refresh the registry ) +
                "with `CrystalLLM.models.refresh`."
      expect_raises(CrystalLLM::ModelNotFoundError, message) { CrystalLLM::Models.new([] of CrystalLLM::Model).find("nope") }
    end
  end

  describe "a name that is one entry's id and another's alias" do
    it "keeps exact matches first when provider preferences tie" do
      name, id = "claude-haiku-4-5", "claude-haiku-4-5-20251001"
      exact = registry_model(name, "anthropic")

      CrystalLLM::Models.new([registry_model(id, "anthropic"), exact]).find(name).should be(exact)
    end

    it "falls back to the exact id when the resolved alias belongs to another provider" do
      name, id = "claude-haiku-4-5", "claude-haiku-4-5-20251001"
      exact = registry_model(name, "anthropic")

      CrystalLLM::Models.new([registry_model(id, "azure"), exact]).find(name, provider: :anthropic).should be(exact)
    end

    it "prefers a first-party alias over another provider with the exact id" do
      name, id = "claude-haiku-4-5", "claude-haiku-4-5-20251001"
      other = registry_model(name, "vertexai")
      aliased = registry_model(id, "anthropic")
      models = CrystalLLM::Models.new([other, aliased])

      models.find(name).should be(aliased)
      models.find(name, provider: :vertexai).should be(other)
    end

    it "ignores providers the alias does not name when resolving a bare name" do
      first_party = registry_model("grok-4.3", "xai")
      aliased = registry_model("xai/grok-4.3", "vertexai")
      unrelated = registry_model("xai/grok-4.3", "perplexity")

      CrystalLLM::Models::Aliases.spec_with({"grok-4.3" => {"vertexai" => "xai/grok-4.3"}}) do
        CrystalLLM::Models.new([unrelated, aliased, first_party]).find("grok-4.3").should be(first_party)
        CrystalLLM::Models.new([unrelated, aliased]).find("grok-4.3").should be(aliased)
      end
    end
  end

  describe "with a provider" do
    it "scopes to the named provider" do
      models = CrystalLLM::Models.new([registry_model("shared", "openai"), registry_model("shared", "openrouter")])
      models.find("shared", provider: :openrouter).provider.should eq("openrouter")
      models.find("shared", provider: "openai").provider.should eq("openai")
    end

    it "prefers the resolved alias" do
      name, id = alias_for("anthropic")
      models = CrystalLLM::Models.new([registry_model(name, "anthropic"), registry_model(id, "anthropic")])
      models.find(name, provider: "anthropic").id.should eq(id)
    end

    it "falls back to the exact id when the resolved alias is not listed" do
      name, _id = alias_for("anthropic")
      models = CrystalLLM::Models.new([registry_model(name, "anthropic")])
      models.find(name, provider: "anthropic").id.should eq(name)
    end

    it "names the provider when nothing matches" do
      expect_raises(CrystalLLM::ModelNotFoundError, %(Unknown model: "nope" for provider: "openai".)) do
        CrystalLLM::Models.new([registry_model("shared", "openrouter")]).find("nope", provider: :openai)
      end
    end

    it "finds unlisted entries" do
      models = CrystalLLM::Models.new([registry_model("old", "openai", %({"unlisted_at": "2026-01-01 00:00:00 UTC"}))])
      models.find("old", provider: :openai).unlisted?.should be_true
      models.find("old").unlisted?.should be_true
    end

    it "asks the provider for the id the registry stores the model under" do
      CrystalLLM::Provider.register(:bedrock, SpecRegistryIdProvider)
      models = CrystalLLM::Models.new([registry_model("claude-fast", "bedrock"), registry_model("eu.claude-fast", "bedrock")])

      models.find("claude-fast", provider: :bedrock).id.should eq("eu.claude-fast")
      CrystalLLM::Models.new([registry_model("claude-fast", "bedrock")]).find("claude-fast", provider: :bedrock)
        .id.should eq("claude-fast")
    end
  end

  describe "deployments" do
    it "answers a deployment with the model it runs, under the deployment's name" do
      CrystalLLM::Provider.register(:azure, SpecDeploymentProvider)
      models = CrystalLLM::Models.new([registry_model("gpt-5", "azure", %({"context_window": 400000}))])
      model = models.find("prod", provider: :azure)

      model.id.should eq("prod")
      model.context_window.should eq(400_000)
      model.metadata["deployed_model_id"].should eq(JSON::Any.new("gpt-5"))
    end

    it "reports a deployment that points to an unknown model as a configuration problem" do
      CrystalLLM::Provider.register(:azure, SpecDeploymentProvider)
      models = CrystalLLM::Models.new([registry_model("gpt-5", "azure")])
      message = %(Deployment "stale" points to unknown model "gone-model" for provider: "azure".)

      expect_raises(CrystalLLM::ConfigurationError, message) { models.find("stale", provider: :azure) }
    end
  end

  describe "replacing the registry" do
    it "replaces previously found entries and removes entries absent from the file" do
      path = File.tempname("crystal_llm_registry", ".json")
      begin
        models = CrystalLLM::Models.new([registry_model("old", "openai"), registry_model("kept", "openai", %({"family": "a"}))])
        models.find("old").id.should eq("old")
        CrystalLLM::Models::Registry::FileStore.new(path).write([registry_model("kept", "openai", %({"family": "b"}))])

        models.load_from_json(path)

        models.find("kept").family.should eq("b")
        expect_raises(CrystalLLM::ModelNotFoundError) { models.find("old") }
      ensure
        File.delete?(path)
      end
    end

    it "invalidates previous lookups when a store reuses its array" do
      original = registry_model("gpt-5.6-luna", "openai")
      replacement = registry_model("gpt-5.6-luna", "openai")
      stored = [original, registry_model("gpt-4.1", "openai")]
      CrystalLLM.config.model_registry_store = LookupSpecStore.new(stored)
      registry = CrystalLLM::Models.new([] of CrystalLLM::Model)
      registry.load_from_store
      registry.find("gpt-5.6-luna").should be(original)

      stored.replace([replacement])
      registry.load_from_store.should be(registry)
      registry.find("gpt-5.6-luna").should be(replacement)
      expect_raises(CrystalLLM::ModelNotFoundError) { registry.find("gpt-4.1", provider: :openai) }
    end

    it "does not reuse an index built before a concurrent reload" do
      original = LookupSpecSlowModel.new(registry_model("gpt-5.6-luna", "openai").to_h)
      replacement = registry_model("gpt-5.6-luna", "openai")
      CrystalLLM.config.model_registry_store = LookupSpecStore.new([replacement])
      registry = CrystalLLM::Models.new([original.as(CrystalLLM::Model)])
      found = Channel(CrystalLLM::Model).new(1)

      spawn { found.send(registry.find("gpt-5.6-luna")) }
      original.started.receive
      registry.load_from_store
      registry.find("gpt-5.6-luna").should be(replacement)
      original.resume.close

      found.receive.should be(original)
      registry.find("gpt-5.6-luna").should be(replacement)
    end

    it "finds refreshed entries and unlisted entries retained by the store" do
      original = registry_model("gpt-5.6-luna", "openai")
      retired = registry_model("gpt-4.1", "openai")
      replacement = registry_model("gpt-5.6-luna", "openai")
      unlisted = registry_model("gpt-4.1", "openai", %({"unlisted_at": "2026-01-01 00:00:00 UTC"}))
      registry = CrystalLLM::Models.new([original, retired])
      CrystalLLM.config.model_registry_store = LookupSpecStore.new([replacement, unlisted])
      registry.find("gpt-5.6-luna").should be(original)
      registry.find("gpt-4.1").should be(retired)

      CrystalLLM::Models.published_source = LookupSpecPublished.new
      registry.refresh.should be(registry)

      registry.find("gpt-5.6-luna").should be(replacement)
      registry.find("gpt-4.1", provider: :openai).should be(unlisted)
      registry.all.should eq([replacement])
    end

    it "replaces previous lookup results with the new provider catalog" do
      original = registry_model("gpt-5.6-luna", "openai")
      replacement = registry_model("gpt-5.6-luna", "openai")
      registry = CrystalLLM::Models.new([original, registry_model("gpt-4.1", "openai")])
      registry.find("gpt-5.6-luna").should be(original)

      CrystalLLM::Models.spec_with_merged([replacement]) do
        registry.refresh_from_providers(remote_only: true).should be(registry)
      end

      registry.find("gpt-5.6-luna", provider: :openai).should be(replacement)
      expect_raises(CrystalLLM::ModelNotFoundError) { registry.find("gpt-4.1") }
    end

    it "copies the array it is given, so later changes to it do not leak in" do
      list = [registry_model("one", "openai")]
      models = CrystalLLM::Models.new(list)
      list << registry_model("two", "openai")

      expect_raises(CrystalLLM::ModelNotFoundError) { models.find("two") }
    end
  end

  describe "#find_configured" do
    it "prefers a configured provider over a more preferred unconfigured one" do
      CrystalLLM::Provider.register(:openai, SpecAlphaProvider)
      CrystalLLM::Provider.register(:openrouter, SpecBetaProvider)
      CrystalLLM.config.spec_beta_api_key = "key"
      models = CrystalLLM::Models.new([registry_model("shared", "openai"), registry_model("shared", "openrouter")])

      models.find_configured("shared").provider.should eq("openrouter")
      models.find("shared").provider.should eq("openai")
    end

    it "keeps provider preference among configured providers" do
      CrystalLLM::Provider.register(:openai, SpecAlphaProvider)
      CrystalLLM::Provider.register(:openrouter, SpecBetaProvider)
      CrystalLLM.config.spec_alpha_api_key = "key"
      CrystalLLM.config.spec_beta_api_key = "key"
      models = CrystalLLM::Models.new([registry_model("shared", "openrouter"), registry_model("shared", "openai")])

      models.find_configured("shared").provider.should eq("openai")
    end

    it "falls back to the preferred provider when no configured provider carries the model" do
      CrystalLLM::Provider.register(:openai, SpecAlphaProvider)
      models = CrystalLLM::Models.new([registry_model("shared", "openai"), registry_model("shared", "openrouter")])

      models.find_configured("shared").provider.should eq("openai")
    end

    it "counts a local provider as configured once its endpoint is set" do
      CrystalLLM::Provider.register(:ollama, SpecLocalProvider)
      models = CrystalLLM::Models.new([registry_model("shared", "openai"), registry_model("shared", "ollama")])

      models.find_configured("shared").provider.should eq("openai")
      CrystalLLM.config.spec_local_api_base = "http://localhost:11434"
      models.find_configured("shared").provider.should eq("ollama")
    end

    it "uses a configured provider's own alias target" do
      name, id = alias_for("bedrock")
      CrystalLLM::Provider.register(:bedrock, SpecBetaProvider)
      CrystalLLM.config.spec_beta_api_key = "key"
      models = CrystalLLM::Models.new([registry_model(id, "bedrock"), registry_model(name, "anthropic")])

      models.find_configured(name).provider.should eq("bedrock")
      models.find_configured(name).id.should eq(id)
    end

    it "uses the given configuration" do
      CrystalLLM::Provider.register(:openrouter, SpecBetaProvider)
      config = CrystalLLM.config.dup
      config.spec_beta_api_key = "key"
      models = CrystalLLM::Models.new([registry_model("shared", "openai"), registry_model("shared", "openrouter")])

      models.find_configured("shared", config: config).provider.should eq("openrouter")
      models.find_configured("shared").provider.should eq("openai")
    end

    it "scopes to the named provider" do
      models = CrystalLLM::Models.new([registry_model("shared", "openai"), registry_model("shared", "openrouter")])
      models.find_configured("shared", provider: :openrouter).provider.should eq("openrouter")
    end
  end

  describe "a configured provider with a stale deployment" do
    it "resolves through another provider that serves the name" do
      CrystalLLM::Provider.register(:azure, SpecDeploymentProvider)
      models = CrystalLLM::Models.new([registry_model("stale", "openai")])

      models.find_configured("stale").provider.should eq("openai")
    end

    it "raises the deployment error when nothing else serves the name" do
      CrystalLLM::Provider.register(:azure, SpecDeploymentProvider)
      models = CrystalLLM::Models.new([registry_model("gpt-5", "azure")])

      expect_raises(CrystalLLM::ConfigurationError, %(Deployment "stale" points to unknown model)) do
        models.find_configured("stale")
      end
    end
  end
end
