# ported from spec/ruby_llm/models_spec.rb @ ruby_llm 2.3.0.

require "./spec_helper"
require "./support/fake_providers"
require "file_utils"

private def sample_models : CrystalLLM::Models
  CrystalLLM::Models.new([
    registry_model("chat-a", "openai", %({"family": "gpt", "modalities": {"input": ["text", "image"], "output": ["text"]},
      "capabilities": ["vision", "streaming"]})),
    registry_model("embed-a", "openai", %({"family": "embedding", "modalities": {"input": ["text"], "output": ["embeddings"]}})),
    registry_model("image-a", "gemini", %({"family": "imagen", "modalities": {"input": ["text"], "output": ["image"]}})),
    registry_model("voice-a", "gemini", %({"family": "tts", "modalities": {"input": ["text"], "output": ["text", "audio"]}})),
    registry_model("old-a", "openai", %({"family": "gpt", "unlisted_at": "2026-01-01 00:00:00 UTC"})),
  ])
end

private class SlowStore < CrystalLLM::Models::Registry::Store
  getter reads = 0

  def read : Array(CrystalLLM::Model)
    @reads += 1
    sleep 20.milliseconds
    [registry_model("slow", "openai")]
  end
end

private class SpecStore < CrystalLLM::Models::Registry::Store
  def initialize(@models : Array(CrystalLLM::Model))
  end

  def read : Array(CrystalLLM::Model)
    @models
  end
end

# Needs no model to moderate, the way a provider with a fixed endpoint does.
private class SpecModeration < CrystalLLM::Provider
  def self.model_required?(*, operation : String) : Bool
    operation != "moderation"
  end

  def api_base : String
    "http://127.0.0.1:9/v1"
  end
end

private class SpecOpenWorld < CrystalLLM::Provider
  def self.assume_models_exist? : Bool
    true
  end

  def api_base : String
    "http://127.0.0.1:9/v1"
  end
end

describe CrystalLLM::Models do
  describe "the global registry" do
    it "loads the bundled registry once" do
      CrystalLLM.models.should be(CrystalLLM::Models.instance)
      CrystalLLM.models.all.size.should be > 1000
    end

    it "loads the registry once when fibers ask for it together" do
      store = SlowStore.new
      CrystalLLM.config.model_registry_store = store
      CrystalLLM::Models.reset!
      registries = Channel(CrystalLLM::Models).new(8)

      8.times { spawn { registries.send(CrystalLLM::Models.instance) } }

      Array.new(8) { registries.receive.object_id }.uniq.size.should eq(1)
      store.reads.should eq(1)
    end

    it "finds transcription support in the bundled registry" do
      CrystalLLM.models.find("whisper-1", provider: "openai").supports?(:transcription).should be_true
      CrystalLLM.models.find("gemini-2.5-flash", provider: "gemini").supports?(:transcription).should be_true
    end

    it "preserves class-level delegation, Enumerable included" do
      first = CrystalLLM.models.all.first
      CrystalLLM::Models.all.size.should eq(CrystalLLM.models.all.size)
      CrystalLLM::Models.first.should be(first)
      CrystalLLM::Models.find(first.id, provider: first.provider).should be(first)
      CrystalLLM::Models.count { |model| model.provider == first.provider }
        .should eq(CrystalLLM::Models.by_provider(first.provider).all.size)
      CrystalLLM::Models.select(&.supports?(:vision)).should_not be_empty
      CrystalLLM::Models.chat_models.all.should_not be_empty
      CrystalLLM::Models.embedding_models.all.should_not be_empty
      CrystalLLM::Models.listed.size.should eq(CrystalLLM::Models.all.size)
      CrystalLLM::Models.unlisted.should be_empty
    end

    it "finds a bundled model through its alias" do
      name, providers = CrystalLLM::Models::Aliases.aliases.find! do |_name, providers|
        providers.any? { |provider, id| CrystalLLM.models.any? { |model| model.id == id && model.provider == provider } }
      end
      found = CrystalLLM.models.find(name)

      providers[found.provider]?.should eq(found.id)
    end

    it "forgets itself on reset" do
      before = CrystalLLM::Models.instance
      CrystalLLM::Models.reset!
      CrystalLLM::Models.instance.should_not be(before)
    end
  end

  describe "filters" do
    it "filters models by provider" do
      sample_models.by_provider(:openai).map(&.id).should eq(%w[chat-a embed-a])
      sample_models.by_provider("gemini").map(&.id).should eq(%w[image-a voice-a])
    end

    it "filters models by family" do
      sample_models.by_family(:gpt).map(&.id).should eq(%w[chat-a])
    end

    it "filters by what models produce" do
      sample_models.chat_models.map(&.id).should eq(%w[chat-a])
      sample_models.embedding_models.map(&.id).should eq(%w[embed-a])
      sample_models.image_models.map(&.id).should eq(%w[image-a])
      sample_models.audio_models.map(&.id).should eq(%w[voice-a])
    end

    it "chains filters in any order with the same result" do
      first = sample_models.by_provider(:openai).chat_models.map(&.id)
      second = sample_models.chat_models.by_provider(:openai).map(&.id)
      first.should eq(second)
    end

    it "supports Enumerable methods" do
      models = sample_models
      models.map(&.id).size.should eq(4)
      models.select(&.supports?(:vision)).map(&.id).should eq(%w[chat-a])
      models.group_by(&.provider).keys.should eq(%w[openai gemini])
      models.first.id.should eq("chat-a")
    end

    it "leaves unlisted models out of every listing method but still finds them" do
      models = sample_models
      models.all.map(&.id).should_not contain("old-a")
      models.listed.should eq(models.all)
      models.unlisted.map(&.id).should eq(%w[old-a])
      models.by_provider(:openai).unlisted.map(&.id).should eq(%w[old-a])
      models.by_family(:gpt).find("old-a").unlisted?.should be_true
      models.all_including_unlisted.size.should eq(5)
    end
  end

  describe ".resolve" do
    # Resolving builds the provider, which checks its configuration.
    before_each do
      CrystalLLM.config.spec_alpha_api_key = "test-key"
      CrystalLLM.config.spec_local_api_base = "http://127.0.0.1:9/v1"
    end

    it "resolves a model and builds its provider" do
      CrystalLLM::Provider.register(:alpha, SpecAlphaProvider)
      CrystalLLM.config.model_registry_store = SpecStore.new([registry_model("alpha-1", "alpha")])
      CrystalLLM::Models.reset!

      model, provider = CrystalLLM::Models.resolve("alpha-1")

      model.not_nil!.id.should eq("alpha-1")
      provider.should be_a(SpecAlphaProvider)
      provider.slug.should eq("alpha")
      provider.config.should be(CrystalLLM.config)
    end

    it "resolves to a configured provider when a preferred one is not configured" do
      CrystalLLM::Provider.register(:openai, SpecAlphaProvider)
      CrystalLLM::Provider.register(:openrouter, SpecBetaProvider)
      config = CrystalLLM.config.dup
      config.spec_alpha_api_key = nil
      config.spec_beta_api_key = "key"
      CrystalLLM.config.model_registry_store = SpecStore.new(
        [registry_model("shared", "openai"), registry_model("shared", "openrouter")]
      )
      CrystalLLM::Models.reset!

      model, provider = CrystalLLM.models.resolve("shared", config: config)

      model.not_nil!.provider.should eq("openrouter")
      provider.should be_a(SpecBetaProvider)
      provider.config.should be(config)
    end

    it "resolves an alias to the Bedrock model when only Bedrock is configured" do
      CrystalLLM::Provider.register(:anthropic, CrystalLLM::Providers::Anthropic)
      CrystalLLM::Provider.register(:bedrock, CrystalLLM::Providers::Bedrock)
      config = CrystalLLM::Configuration.new
      config.bedrock_api_key = "test"
      config.bedrock_secret_key = "test"
      config.bedrock_region = "us-east-1"

      model, provider = CrystalLLM::Models.resolve("claude-haiku-4-5", config: config)

      model.not_nil!.id.should eq(CrystalLLM::Models.find("claude-haiku-4-5", provider: :bedrock, config: config).id)
      provider.should be_a(CrystalLLM::Providers::Bedrock)
    end

    it "names the preferred provider when no configured provider carries the model" do
      CrystalLLM::Provider.register(:openrouter, CrystalLLM::Providers::OpenRouter)
      CrystalLLM::Provider.register(:perplexity, CrystalLLM::Providers::Perplexity)

      expect_raises(CrystalLLM::ConfigurationError, /Perplexity provider is not configured/) do
        CrystalLLM::Models.resolve("openai/gpt-5.6-luna", config: CrystalLLM::Configuration.new)
      end
    end

    it "reports a deprecated model it resolves" do
      CrystalLLM::Provider.register(:alpha, SpecAlphaProvider)
      retiring = registry_model("alpha-1", "alpha", %({"metadata": {"shutdown_date": "2999-01-01"}}))
      CrystalLLM.config.model_registry_store = SpecStore.new([retiring])
      CrystalLLM::Models.reset!
      config = CrystalLLM.config.dup
      config.model_deprecation_behavior = "raise"

      expect_raises(CrystalLLM::DeprecationError, /alpha-1 is deprecated and shuts down on 2999-01-01/) do
        CrystalLLM::Models.resolve("alpha-1", provider: :alpha, config: config)
      end
    end

    it "requires the provider of a resolved model to be registered" do
      CrystalLLM.config.model_registry_store = SpecStore.new([registry_model("lonely", "nowhere")])
      CrystalLLM::Models.reset!

      expect_raises(CrystalLLM::Error, %(Unknown provider: "nowhere". Available providers: )) do
        CrystalLLM::Models.resolve("lonely")
      end
    end

    it "requires a provider when assuming the model exists" do
      expect_raises(ArgumentError, "Provider must be specified if assume_model_exists is true") do
        CrystalLLM::Models.resolve("anything", assume_model_exists: true)
      end
    end

    it "assumes capabilities for an id the registry does not list" do
      CrystalLLM::Provider.register(:alpha, SpecAlphaProvider)

      model, provider = CrystalLLM::Models.resolve("brand-new", provider: :alpha, assume_model_exists: true)

      model.not_nil!.id.should eq("brand-new")
      model.not_nil!.provider.should eq("alpha")
      model.not_nil!.metadata.has_key?("warning").should be_true
      provider.should be_a(SpecAlphaProvider)
    end

    it "uses registry metadata before assuming" do
      CrystalLLM::Provider.register(:alpha, SpecAlphaProvider)
      CrystalLLM.config.model_registry_store = SpecStore.new([registry_model("known", "alpha", %({"context_window": 99}))])
      CrystalLLM::Models.reset!

      model, _provider = CrystalLLM::Models.resolve("known", provider: :alpha, assume_model_exists: true)

      model.not_nil!.context_window.should eq(99)
    end

    it "assumes models exist for local providers and providers that say so" do
      CrystalLLM::Provider.register(:ollama, SpecLocalProvider)
      CrystalLLM::Provider.register(:open, SpecOpenWorld)

      CrystalLLM::Models.resolve("llama-next", provider: :ollama)[0].not_nil!.id.should eq("llama-next")
      CrystalLLM::Models.resolve("anything", provider: :open)[0].not_nil!.provider.should eq("open")
    end

    it "falls back to the default model" do
      CrystalLLM::Provider.register(:ollama, SpecLocalProvider)
      CrystalLLM::Models.resolve(nil, provider: :ollama, default_model: "llama-default")[0].not_nil!.id
        .should eq("llama-default")
    end

    it "needs no model for an operation the provider runs without one" do
      CrystalLLM::Provider.register(:moderator, SpecModeration)

      model, provider = CrystalLLM::Models.resolve(nil, provider: :moderator, operation: :moderation)
      model.should be_nil
      provider.should be_a(SpecModeration)

      expect_raises(ArgumentError, "moderation does not accept a model") do
        CrystalLLM::Models.resolve("some-model", provider: :moderator, operation: :moderation)
      end
    end

    it "reports a missing model id as an unknown model" do
      expect_raises(CrystalLLM::ModelNotFoundError, "Unknown model: nil") { CrystalLLM::Models.resolve(nil) }
    end
  end

  describe "loading" do
    it "uses a valid registry file when one exists" do
      path = File.tempname("crystal_llm_models", ".json")
      begin
        CrystalLLM::Models::Registry::FileStore.new(path).write([registry_model("from-file", "openai")])
        CrystalLLM.config.model_registry_file = path
        CrystalLLM::Models.reset!

        CrystalLLM.models.map(&.id).should eq(["from-file"])
      ensure
        File.delete?(path)
      end
    end

    it "falls back to the bundle when the registry file is corrupt, with a warning" do
      path = File.tempname("crystal_llm_models", ".json")
      begin
        File.write(path, "{ not json")
        CrystalLLM.config.model_registry_file = path
        CrystalLLM::Models.reset!

        output = capture_log { CrystalLLM.models.all.size.should be > 1000 }
        output.should contain("Ignoring invalid model registry file #{path}")
      ensure
        File.delete?(path)
      end
    end

    it "prefers the configured store, and ignores an empty one" do
      CrystalLLM.config.model_registry_store = SpecStore.new([registry_model("from-store", "openai")])
      CrystalLLM::Models.reset!
      CrystalLLM.models.map(&.id).should eq(["from-store"])

      CrystalLLM.config.model_registry_store = SpecStore.new([] of CrystalLLM::Model)
      CrystalLLM::Models.reset!
      CrystalLLM.models.all.size.should be > 1000
      CrystalLLM::Models.models_from_store(nil).should be_nil
    end

    it "keeps the main catalog's entry for a model a provider's catalog lists too" do
      path = File.tempname("crystal_llm_shipped", ".json")
      begin
        CrystalLLM::Models::Registry::FileStore.new(path).write([
          registry_model("both", "alpha", %({"name": "Provider catalog"})), registry_model("extra", "alpha"),
        ])
        CrystalLLM::Provider.register(:alpha, SpecAlphaProvider, models: path)
        CrystalLLM.config.model_registry_store = SpecStore.new([
          registry_model("both", "alpha", %({"name": "Main catalog"})),
        ])
        CrystalLLM::Models.reset!

        CrystalLLM.models.map(&.id).sort!.should eq(%w[both extra])
        CrystalLLM.models.find("both").name.should eq("Main catalog")
      ensure
        File.delete?(path)
      end
    end

    it "merges the catalogs providers ship into the registry, keeping only their own models" do
      path = File.tempname("crystal_llm_provider_models", ".json")
      begin
        CrystalLLM::Models::Registry::FileStore.new(path).write(
          [registry_model("alpha-own", "alpha"), registry_model("smuggled", "openai")]
        )
        CrystalLLM::Provider.register(:alpha, SpecAlphaProvider, models: path)
        CrystalLLM.config.model_registry_store = SpecStore.new([registry_model("base", "openai")])
        CrystalLLM::Models.reset!

        CrystalLLM::Models.models_from_provider_gems.map(&.id).should eq(["alpha-own"])
        CrystalLLM.models.map(&.id).should eq(%w[alpha-own base])
      ensure
        File.delete?(path)
      end
    end

    describe "#load_from_store" do
      it "raises when no store is configured" do
        expect_raises(CrystalLLM::ModelRegistryError, "No model registry store is configured") do
          sample_models.load_from_store
        end
      end

      it "replaces the registry with the store contents" do
        CrystalLLM.config.model_registry_store = SpecStore.new([registry_model("stored", "openai")])
        models = sample_models
        models.load_from_store.should be(models)
        models.map(&.id).should eq(["stored"])
      end
    end
  end

  describe "#save_to_json" do
    it "saves to and loads from a custom file path" do
      path = File.tempname("crystal_llm_models", ".json")
      begin
        models = sample_models
        models.save_to_json(path).should be(models)

        saved = JSON.parse(File.read(path)).as_a
        saved.map(&.["id"].as_s).should eq(%w[chat-a embed-a image-a voice-a])
        saved.first.as_h.keys.should eq(%w[id name provider family created_at context_window max_output_tokens
          knowledge_cutoff modalities capabilities pricing metadata])

        loaded = CrystalLLM::Models.new([] of CrystalLLM::Model).load_from_json(path)
        loaded.map(&.to_h).should eq(models.map(&.to_h))
      ensure
        File.delete?(path)
      end
    end

    it "saves to the configured registry file by default" do
      path = File.tempname("crystal_llm_models", ".json")
      begin
        CrystalLLM.config.model_registry_file = path
        sample_models.save_to_json
        File.exists?(path).should be_true
      ensure
        File.delete?(path)
      end
    end
  end
end
