# ported from spec/ruby_llm/models_merge_spec.rb @ ruby_llm 2.3.0 with spec providers
# in place of the real ones.

require "./spec_helper"
require "./support/fake_providers"

private MODELS_DEV_ENTRY = %({
  "id": "gpt-test-1", "name": "GPT Test 1", "family": "gpt-test",
  "release_date": "2025-01-15", "last_updated": "2025-02-01", "knowledge": "2024-01-01",
  "tool_call": true, "structured_output": true, "reasoning": true,
  "reasoning_options": [{"type": "effort", "values": ["low", "high"]}, {"type": "budget_tokens", "min": 1024}],
  "modalities": {"input": ["text", "image", "telepathy"], "output": ["text"]},
  "limit": {"context": 128000, "output": 4096},
  "cost": {"input": 1.25, "output": 5.0, "cache_read": 0.5, "cache_write": 2.5, "reasoning": 10.0}
})

private def attributes(overrides : String = "{}", slug = "alpha", key = "alpha") : Hash(String, JSON::Any)
  CrystalLLM::Models.models_dev_model_attributes(json_hash(MODELS_DEV_ENTRY).merge(json_hash(overrides)), slug, key)
end

private def models_dev(id : String, provider : String, extra : String = "{}") : CrystalLLM::Model
  registry_model(id, provider, %({"metadata": {"source": "models.dev"}})).tap do |model|
    return CrystalLLM::Model.new(model.to_h.merge(json_hash(extra))) unless extra == "{}"
  end
end

# Adds tool_choice wherever a model calls functions, and maps a dated
# snapshot onto its models.dev base entry.
private module SpecAugmenter
  extend CrystalLLM::Provider::CapabilityAugmenter

  def self.augment(capabilities : Array(String), *, model_id : String?,
                   modalities : Hash(String, JSON::Any)) : Array(String)
    capabilities.includes?("function_calling") ? (capabilities + ["tool_choice"]).uniq : capabilities
  end
end

private class SpecAugmentingProvider < CrystalLLM::Provider
  def self.capabilities : CrystalLLM::Provider::CapabilityAugmenter?
    SpecAugmenter
  end

  def self.models_dev_model_id(id : String) : String
    id.sub(/@\d+\z/, "")
  end

  def self.models_dev_alias(model_id : String, models_dev_by_key : Hash(String, CrystalLLM::Model),
                            provider_model : CrystalLLM::Model? = nil) : CrystalLLM::Model?
    base = models_dev_by_key["augmented:#{model_id.sub(/-\d{4}-\d{2}-\d{2}\z/, "")}"]?
    base.try { |model| CrystalLLM::Model.new(model.to_h.merge({"id" => JSON::Any.new(model_id)})) }
  end
end

private def catalog(json : String) : Proc(JSON::Any)
  -> { JSON.parse(json) }
end

describe CrystalLLM::Models do
  describe ".fetch_provider_models" do
    it "collects models from every configured provider" do
      CrystalLLM::Provider.register(:alpha, SpecAlphaProvider)
      CrystalLLM::Provider.register(:beta, SpecBetaProvider)
      CrystalLLM::Provider.register(:unconfigured, SpecLocalProvider)
      CrystalLLM.config.spec_alpha_api_key = "key"
      CrystalLLM.config.spec_beta_api_key = "key"
      SpecAlphaProvider.listing = [registry_model("a1", "alpha")]
      SpecBetaProvider.listing = [registry_model("b1", "beta"), registry_model("b2", "beta")]

      result = CrystalLLM::Models.fetch_provider_models

      result.models.map(&.id).should eq(%w[a1 b1 b2])
      result.fetched_providers.should eq(%w[alpha beta])
      result.configured_names.should eq(%w[Alpha SpecBetaProvider])
      result.failed.should be_empty
      result.empty.should be_empty
    end

    it "treats a provider that lists nothing as one that did not answer" do
      CrystalLLM::Provider.register(:alpha, SpecAlphaProvider)
      CrystalLLM.config.spec_alpha_api_key = "key"

      result = CrystalLLM::Models.fetch_provider_models

      result.fetched_providers.should be_empty
      result.empty.map(&.slug).should eq(["alpha"])
      result.empty.map(&.name).should eq(["Alpha"])
    end

    # Their catalogs belong to the signed-in account.
    it "counts providers with an account-specific catalog as empty, not failed" do
      CrystalLLM::Provider.register(:antigravity, CrystalLLM::Providers::Antigravity)
      CrystalLLM::Provider.register(:claude_code, CrystalLLM::Providers::ClaudeCode)
      CrystalLLM::Provider.register(:codex, CrystalLLM::Providers::Codex)
      CrystalLLM::Provider.register(:copilot, CrystalLLM::Providers::Copilot)
      CrystalLLM.config.antigravity_home = CrystalLLM.config.claude_code_home = Path.home.to_s
      CrystalLLM.config.codex_home = Path.home.to_s
      CrystalLLM.config.copilot_token = "plan-token"

      result = CrystalLLM::Models.fetch_provider_models(remote_only: false)

      result.failed.should be_empty
      result.empty.map(&.slug).should eq(%w[antigravity claude_code codex copilot])
    end

    it "records a provider that fails instead of aborting the refresh" do
      CrystalLLM::Provider.register(:alpha, SpecAlphaProvider)
      CrystalLLM::Provider.register(:beta, SpecBetaProvider)
      CrystalLLM.config.spec_alpha_api_key = "key"
      CrystalLLM.config.spec_beta_api_key = "key"
      SpecAlphaProvider.listing = IO::TimeoutError.new("timed out")
      SpecBetaProvider.listing = [registry_model("b1", "beta")]

      result = CrystalLLM::Models.fetch_provider_models

      result.models.map(&.id).should eq(["b1"])
      result.failed.map(&.slug).should eq(["alpha"])
      result.failed.first.error.should be_a(IO::TimeoutError)
    end

    it "skips local providers unless asked for them" do
      CrystalLLM::Provider.register(:local, SpecLocalProvider)
      CrystalLLM.config.spec_local_api_base = "http://localhost"
      SpecLocalProvider.listing = [registry_model("l1", "local")]

      CrystalLLM::Models.fetch_provider_models.models.should be_empty
      CrystalLLM::Models.fetch_provider_models(remote_only: true).models.should be_empty
      CrystalLLM::Models.fetch_provider_models(remote_only: false).models.map(&.id).should eq(["l1"])
    end

    it "leaves the providers that ship their own catalog out" do
      CrystalLLM::Provider.register(:alpha, SpecAlphaProvider, models: "/nonexistent/models.json")
      CrystalLLM.config.spec_alpha_api_key = "key"
      SpecAlphaProvider.listing = [registry_model("a1", "alpha")]

      CrystalLLM::Models.fetch_provider_models.models.should be_empty
    end
  end

  describe ".log_provider_fetch" do
    it "warns once per failed provider and about each that listed nothing" do
      fetch = CrystalLLM::Models::ProviderFetch.new(["Alpha", "Beta"])
      fetch.failed << CrystalLLM::Models::ProviderFailure.new("Alpha", "alpha", IO::TimeoutError.new("timed out"))
      fetch.empty << CrystalLLM::Models::EmptyProvider.new("Beta", "beta")

      output = capture_log { CrystalLLM::Models.log_provider_fetch(fetch) }

      output.should contain("Fetching models from providers: Alpha, Beta")
      output.should contain("Failed to fetch Alpha models (IO::TimeoutError: timed out). Keeping existing.")
      output.should contain("Beta listed no models. Keeping existing.")
    end
  end

  describe ".log_models_dev_fetch" do
    it "stays quiet on a successful fetch and warns when falling back to cached data" do
      quiet = capture_log { CrystalLLM::Models.log_models_dev_fetch(CrystalLLM::Models::ModelsDevFetch.new([] of CrystalLLM::Model, true)) }
      loud = capture_log { CrystalLLM::Models.log_models_dev_fetch(CrystalLLM::Models::ModelsDevFetch.new([] of CrystalLLM::Model, false)) }

      quiet.should be_empty
      loud.should contain("Using cached models.dev data due to fetch failure.")
    end
  end

  describe ".fetch_models_dev_models" do
    it "maps the models.dev catalogs each registered provider names onto Model instances" do
      CrystalLLM::Provider.register(:alpha, SpecAlphaProvider)
      CrystalLLM::Models.models_dev_catalog_fetcher = catalog(%({
        "alpha": {"models": {"one": #{MODELS_DEV_ENTRY}}},
        "alpha-agent": {"models": {"two": {"id": "agent-1", "name": "Agent"}}},
        "stranger": {"models": {"three": {"id": "ignored"}}}}))

      fetch = CrystalLLM::Models.fetch_models_dev_models([] of CrystalLLM::Model)

      fetch.fetched.should be_true
      fetch.models.map(&.id).should eq(%w[gpt-test-1 agent-1])
      fetch.models.map(&.provider).uniq.should eq(["alpha"])
      fetch.models.last.metadata["provider_id"].should eq(JSON::Any.new("alpha-agent"))
    end

    it "keeps a models.dev catalog with the provider that claimed it first" do
      CrystalLLM::Provider.register(:alpha, SpecAlphaProvider)
      CrystalLLM::Provider.register(:alpha_too, SpecAlphaProvider)

      CrystalLLM::Models.models_dev_provider_slugs.should eq({"alpha" => "alpha", "alpha-agent" => "alpha"})
    end

    it "leaves out entries without an id" do
      CrystalLLM::Provider.register(:alpha, SpecAlphaProvider)
      CrystalLLM::Models.parse_models_dev_catalog(
        JSON.parse(%({"alpha": {"models": {"a": {"name": "No id"}, "b": {"id": "kept"}}}}))
      ).map(&.id).should eq(["kept"])
    end

    it "keeps the models.dev entries it already had when the answer carries no models" do
      CrystalLLM::Provider.register(:alpha, SpecAlphaProvider)
      CrystalLLM::Models.models_dev_catalog_fetcher = catalog(%({"stranger": {"models": {}}}))
      existing = [models_dev("kept", "alpha"), registry_model("listed", "alpha")]

      output = capture_log do
        fetch = CrystalLLM::Models.fetch_models_dev_models(existing)
        fetch.fetched.should be_false
        fetch.models.map(&.id).should eq(["kept"])
      end
      output.should contain("models.dev returned no models CrystalLLM knows a provider for")
    end

    it "keeps the models.dev entries it already had when the fetch fails or answers nonsense" do
      existing = [models_dev("kept", "alpha")]
      CrystalLLM::Models.models_dev_catalog_fetcher = -> { raise IO::TimeoutError.new("timed out"); JSON::Any.new(nil) }
      CrystalLLM::Models.fetch_models_dev_models(existing).models.map(&.id).should eq(["kept"])

      CrystalLLM::Models.models_dev_catalog_fetcher = catalog("[]")
      output = capture_log { CrystalLLM::Models.fetch_models_dev_models(existing).fetched.should be_false }
      output.should contain("instead of a catalog")
    end

    it "cannot reach models.dev on its own until the transport is ported" do
      capture_log { CrystalLLM::Models.fetch_models_dev_models([] of CrystalLLM::Model).fetched.should be_false }
    end
  end

  describe ".models_dev_model_attributes" do
    it "converts a models.dev payload into registry data" do
      data = attributes

      data["id"].should eq(JSON::Any.new("gpt-test-1"))
      data["name"].should eq(JSON::Any.new("GPT Test 1"))
      data["provider"].should eq(JSON::Any.new("alpha"))
      data["family"].should eq(JSON::Any.new("gpt-test"))
      data["created_at"].should eq(JSON::Any.new("2025-01-15 00:00:00 UTC"))
      data["context_window"].should eq(JSON::Any.new(128_000_i64))
      data["max_output_tokens"].should eq(JSON::Any.new(4096_i64))
      data["knowledge_cutoff"].should eq(JSON::Any.new("2024-01-01"))
      data["modalities"].should eq(JSON.parse(%({"input": ["text", "image"], "output": ["text"]})))
      data["capabilities"].should eq(JSON.parse(%(["function_calling", "structured_output", "reasoning", "vision"])))
      data.has_key?("reasoning_options").should be_false
      data["pricing"].should eq(JSON.parse(%({"text_tokens": {"standard": {"input_per_million": 1.25,
        "output_per_million": 5.0, "cache_read_input_per_million": 0.5, "cache_write_input_per_million": 2.5,
        "reasoning_output_per_million": 10.0}}})))
      metadata = data["metadata"].as_h
      metadata["source"].should eq(JSON::Any.new("models.dev"))
      metadata["provider_id"].should eq(JSON::Any.new("alpha"))
      metadata["last_updated"].should eq(JSON::Any.new("2025-02-01"))
      metadata["cost"].should eq(json_hash(MODELS_DEV_ENTRY)["cost"])
      metadata["limit"].should eq(json_hash(MODELS_DEV_ENTRY)["limit"])
      metadata["tool_call"].should eq(JSON::Any.new(true))
      CrystalLLM::Model.new(data).reasoning_options.size.should eq(2)
    end

    it "falls back to the id for the name" do
      attributes(%({"name": null}))["name"].should eq(JSON::Any.new("gpt-test-1"))
    end

    it "normalizes month-only release dates to the first day of the month" do
      attributes(%({"release_date": "2025-03"}))["created_at"].should eq(JSON::Any.new("2025-03-01 00:00:00 UTC"))
    end

    it "falls back to last_updated when release_date is missing" do
      attributes(%({"release_date": " "}))["created_at"].should eq(JSON::Any.new("2025-02-01 00:00:00 UTC"))
    end

    it "keeps created_at nil when both dates are missing" do
      attributes(%({"release_date": null, "last_updated": null}))["created_at"].raw.should be_nil
    end

    it "marks video input" do
      data = attributes(%({"modalities": {"input": ["video"], "output": ["text"]}, "tool_call": false, "reasoning": false,
        "reasoning_options": null, "structured_output": null}))
      data["capabilities"].should eq(JSON.parse(%(["vision", "video"])))
      data["metadata"].as_h["tool_call"].should eq(JSON::Any.new(false))
      data["metadata"].as_h.has_key?("structured_output").should be_false
    end

    it "gives embedding models text input and embeddings output" do
      data = attributes(%({"id": "text-embedding-test", "modalities": {"input": [], "output": ["text"]}}))
      data["modalities"].should eq(JSON.parse(%({"input": ["text"], "output": ["embeddings"]})))
    end

    it "asks the provider for the id it registers and for extra capabilities" do
      CrystalLLM::Provider.register(:augmented, SpecAugmentingProvider)
      data = attributes(%({"id": "gpt-test-1@20250115"}), "augmented", "augmented")

      data["id"].should eq(JSON::Any.new("gpt-test-1"))
      data["capabilities"].as_a.map(&.as_s).should contain("tool_choice")
    end

    it "does not infer transcription from audio input for a provider that reports none" do
      CrystalLLM::Provider.register(:openrouter, CrystalLLM::Providers::OpenRouter)
      data = attributes(%({"modalities": {"input": ["audio"], "output": ["text"]}}), "openrouter", "openrouter")

      data["capabilities"].as_a.map(&.as_s).should_not contain("transcription")
    end

    it "maps models.dev context tiers into text_tokens.long_context" do
      data = attributes(%({"cost": {"input": 5.0, "output": 30.0, "tiers": [
        {"input": 10.0, "output": 45.0, "tier": {"type": "context", "size": 272000}}]}}))

      data["pricing"].as_h["text_tokens"].should eq(JSON.parse(%({
        "standard": {"input_per_million": 5.0, "output_per_million": 30.0},
        "long_context": {"input_per_million": 10.0, "output_per_million": 45.0},
        "long_context_threshold": 272000})))
    end
  end

  describe ".models_dev_pricing" do
    it "returns nothing when models.dev reports no cost" do
      CrystalLLM::Models.models_dev_pricing(nil).should be_empty
      CrystalLLM::Models.models_dev_pricing(json_hash("{}")).should be_empty
    end

    it "reads audio token prices" do
      CrystalLLM::Models.models_dev_pricing(json_hash(%({"input_audio": 40, "output_audio": 80})))
        .should eq(json_hash(%({"audio_tokens": {"standard": {"input_per_million": 40, "output_per_million": 80}}})))
    end

    it "reads per-million prices for characters, audio seconds, and search units" do
      CrystalLLM::Models.models_dev_pricing(json_hash(%({"characters": 30, "audio_seconds": 100, "search_units": 2000})))
        .should eq(json_hash(%({"characters": {"standard": {"input_per_million": 30}},
          "audio_seconds": {"standard": {"input_per_million": 100}},
          "search_units": {"standard": {"input_per_million": 2000}}})))
    end
  end

  describe ".normalize_models_dev_modalities" do
    it "returns empty lists when models.dev omits modalities" do
      CrystalLLM::Models.normalize_models_dev_modalities(nil).should eq(json_hash(%({"input": [], "output": []})))
    end

    it "keeps the modalities it knows, in the order given" do
      CrystalLLM::Models.normalize_models_dev_modalities(JSON.parse(%({"input": ["pdf", null, "smell", "text"], "output": ["rerank", "judgment", "hologram"]})))
        .should eq(json_hash(%({"input": ["pdf", "text"], "output": ["rerank", "judgment"]})))
    end
  end

  describe ".normalize_models_dev_knowledge" do
    it "parses a cutoff and ignores an unparseable one" do
      CrystalLLM::Models.normalize_models_dev_knowledge(JSON::Any.new("2024-06-01")).should eq("2024-06-01")
      CrystalLLM::Models.normalize_models_dev_knowledge(JSON::Any.new("2024-06")).should eq("2024-06-01")
      CrystalLLM::Models.normalize_models_dev_knowledge(JSON::Any.new("last summer")).should be_nil
      CrystalLLM::Models.normalize_models_dev_knowledge(nil).should be_nil
    end
  end

  describe ".blank_value?" do
    it "treats nil, empty collections and all-blank hashes as blank" do
      [nil, JSON.parse("null"), JSON.parse(%("")), JSON.parse("[]"), JSON.parse("{}"),
       JSON.parse(%({"input": [], "output": null}))].each do |value|
        CrystalLLM::Models.blank_value?(value).should be_true
      end
    end

    it "treats anything with content as present" do
      [JSON.parse("0"), JSON.parse("false"), JSON.parse(%("x")), JSON.parse("[1]"), JSON.parse(%({"input": ["text"]}))].each do |value|
        CrystalLLM::Models.blank_value?(value).should be_false
      end
    end
  end

  describe ".add_provider_metadata" do
    it "fills every blank models.dev field from the provider entry" do
      models_dev_model = model_from(%({"id": "m", "provider": "alpha", "name": "", "metadata": {"source": "models.dev"}}))
      provider_model = model_from(%({"id": "m", "provider": "alpha", "name": "Listed", "family": "fam",
        "created_at": "2025-01-01 00:00:00 UTC", "context_window": 1000, "max_output_tokens": 100,
        "knowledge_cutoff": "2024-06-01", "modalities": {"input": ["text"], "output": ["text"]},
        "capabilities": ["streaming"], "pricing": {"text_tokens": {"standard": {"input_per_million": 1}}},
        "metadata": {"owned_by": "alpha", "source": "provider"}}))

      merged = CrystalLLM::Models.add_provider_metadata(models_dev_model, provider_model)

      merged.name.should eq("Listed")
      merged.family.should eq("fam")
      merged.created_at.should eq(Time.utc(2025, 1, 1))
      merged.context_window.should eq(1000)
      merged.max_output_tokens.should eq(100)
      merged.knowledge_cutoff.should eq(Time.utc(2024, 6, 1))
      merged.modalities.input.should eq(["text"])
      merged.capabilities.should eq(["streaming"])
      merged.price(:input).should eq(1.0)
      merged.metadata.should eq(json_hash(%({"owned_by": "alpha", "source": "models.dev"})))
    end

    it "keeps the models.dev values it does have" do
      models_dev_model = model_from(%({"id": "m", "provider": "alpha", "name": "Catalog", "context_window": 5,
        "modalities": {"input": ["text", "image"], "output": ["text"]}}))
      provider_model = model_from(%({"id": "m", "provider": "alpha", "name": "Listed", "context_window": 9,
        "modalities": {"input": ["text"], "output": ["text"]}}))

      merged = CrystalLLM::Models.add_provider_metadata(models_dev_model, provider_model)

      merged.name.should eq("Catalog")
      merged.context_window.should eq(5)
      merged.modalities.input.should eq(%w[text image])
    end

    it "fills missing pricing rates without replacing models.dev rates" do
      models_dev_model = model_from(%({"id": "m", "provider": "alpha", "name": "M",
        "pricing": {"text_tokens": {"standard": {"input_per_million": 2}}}}))
      provider_model = model_from(%({"id": "m", "provider": "alpha", "name": "M",
        "pricing": {"text_tokens": {"standard": {"input_per_million": 9, "output_per_million": 8}, "batch": {"input_per_million": 1}}}}))

      merged = CrystalLLM::Models.add_provider_metadata(models_dev_model, provider_model)

      merged.registry_pricing.to_h.should eq(json_hash(%({"text_tokens": {
        "standard": {"input_per_million": 2, "output_per_million": 8}, "batch": {"input_per_million": 1}}})))
    end

    it "merges the registry price of a provider entry the configuration prices" do
      provider_model = model_from(%({"id": "m", "provider": "alpha", "name": "M",
        "pricing": {"text_tokens": {"standard": {"input_per_million": 9}}}}))
      CrystalLLM.config.price "m", provider: "alpha", text_tokens: {standard: {input_per_million: 1}}
      merged = CrystalLLM::Models.add_provider_metadata(registry_model("m", "alpha"), provider_model)

      merged.registry_pricing.text_tokens.input.should eq(9.0)
    end

    it "keeps models.dev authoritative for the capabilities it reports on" do
      models_dev_model = model_from(%({"id": "test-model", "name": "Test Model", "provider": "alpha",
        "modalities": {"input": ["text"], "output": ["text"]}, "capabilities": ["function_calling"],
        "metadata": {"source": "models.dev", "tool_call": true, "reasoning": false}}))
      provider_model = model_from(%({"id": "test-model", "name": "Test Model", "provider": "alpha",
        "capabilities": ["streaming", "function_calling", "reasoning", "vision", "structured_output"]}))

      merged = CrystalLLM::Models.add_provider_metadata(models_dev_model, provider_model)

      merged.capabilities.sort.should eq(%w[function_calling streaming structured_output])
    end

    it "normalizes embedding modalities on the merged entry" do
      merged = CrystalLLM::Models.add_provider_metadata(
        registry_model("text-embedding-x", "alpha"),
        registry_model("text-embedding-x", "alpha", %({"modalities": {"input": [], "output": ["text"]}}))
      )
      merged.modalities.to_h.should eq(json_hash(%({"input": ["text"], "output": ["embeddings"]})))
    end

    it "prefers a provider-reported non-chat operation over a models.dev chat classification" do
      merged = CrystalLLM::Models.add_provider_metadata(
        registry_model("whisper-x", "alpha", %({"modalities": {"input": ["audio"], "output": ["text"]}})),
        registry_model("whisper-x", "alpha", %({"modalities": {"input": ["text"], "output": ["audio"]}}))
      )
      merged.type.should eq("audio")
    end
  end

  describe ".find_models_dev_model" do
    it "prefers a direct hit" do
      direct = registry_model("m", "alpha")
      CrystalLLM::Models.find_models_dev_model("alpha:m", {"alpha:m" => direct}).should be(direct)
    end

    it "asks the provider for an alias, and finds nothing for an unknown provider" do
      CrystalLLM::Provider.register(:augmented, SpecAugmentingProvider)
      index = {"augmented:gpt-x" => registry_model("gpt-x", "augmented", %({"family": "base"}))}

      found = CrystalLLM::Models.find_models_dev_model("augmented:gpt-x-2025-01-01", index)
      found.not_nil!.id.should eq("gpt-x-2025-01-01")
      found.not_nil!.family.should eq("base")
      CrystalLLM::Models.find_models_dev_model("nowhere:gpt-x", index).should be_nil
    end
  end

  describe ".merge_models" do
    it "merges by provider and id, sorting the result" do
      provider_models = [registry_model("z", "beta"), registry_model("a", "beta", %({"family": "listed"})),
                         registry_model("only-listed", "alpha")]
      catalog_models = [models_dev("a", "beta"), models_dev("only-catalog", "alpha")]

      merged = CrystalLLM::Models.merge_models(provider_models, catalog_models)

      merged.map { |model| "#{model.provider}:#{model.id}" }
        .should eq(%w[alpha:only-catalog alpha:only-listed beta:a beta:z])
      merged[2].family.should eq("listed")
      merged[2].metadata["source"].should eq(JSON::Any.new("models.dev"))
    end

    it "matches a models.dev entry to a provider model through the aliases the provider reports" do
      listed = registry_model("mistral-large-2411", "alpha", %({"metadata": {"aliases": ["mistral-large-latest"]}}))
      merged = CrystalLLM::Models.merge_models([listed], [models_dev("mistral-large-latest", "alpha")])

      merged.map(&.id).should eq(%w[mistral-large-2411 mistral-large-latest])
      merged.last.metadata["aliases"].should eq(JSON.parse(%(["mistral-large-latest"])))
    end

    it "augments the capabilities of models only a provider lists" do
      CrystalLLM::Provider.register(:augmented, SpecAugmentingProvider)
      plain = registry_model("plain", "augmented")
      caller = registry_model("caller", "augmented", %({"capabilities": ["function_calling"]}))

      merged = CrystalLLM::Models.merge_models([plain, caller], [] of CrystalLLM::Model)

      merged.find!(&.id.==("plain")).should be(plain)
      merged.find!(&.id.==("caller")).capabilities.should eq(%w[function_calling tool_choice])
    end
  end

  describe ".merge_with_existing" do
    it "keeps models from providers that were not refreshed and replaces those that were" do
      existing = [registry_model("old-alpha", "alpha"), registry_model("kept-beta", "beta")]
      fetch = CrystalLLM::Models::ProviderFetch.new
      fetch.models << registry_model("new-alpha", "alpha")
      fetch.fetched_providers << "alpha"

      merged = CrystalLLM::Models.merge_with_existing(existing, fetch, CrystalLLM::Models::ModelsDevFetch.new([] of CrystalLLM::Model, true))

      merged.map(&.id).should eq(%w[new-alpha kept-beta])
    end

    it "falls back to the existing models.dev entries when the fetch failed" do
      existing = [models_dev("catalog", "alpha"), registry_model("listed", "alpha")]
      fallback = CrystalLLM::Models::ModelsDevFetch.new([existing.first], false)

      merged = CrystalLLM::Models.merge_with_existing(existing, CrystalLLM::Models::ProviderFetch.new, fallback)

      merged.map(&.id).should eq(%w[catalog listed])
    end

    describe "a model models.dev dropped" do
      it "keeps its last models.dev metadata while its provider still lists it, and reports it" do
        existing = [models_dev("dropped", "alpha", %({"context_window": 77}))]
        fetch = CrystalLLM::Models::ProviderFetch.new
        fetch.models << registry_model("dropped", "alpha")
        fetch.fetched_providers << "alpha"

        output = capture_log do
          merged = CrystalLLM::Models.merge_with_existing(existing, fetch, CrystalLLM::Models::ModelsDevFetch.new([] of CrystalLLM::Model, true))
          merged.map(&.id).should eq(["dropped"])
          merged.first.context_window.should eq(77)
        end
        output.should contain("kept from the previous registry: alpha:dropped (missing from models.dev)")
      end

      it "lets models.dev win whenever it has the model" do
        existing = [models_dev("m", "alpha", %({"context_window": 77}))]
        fetch = CrystalLLM::Models::ProviderFetch.new
        fetch.models << registry_model("m", "alpha")
        fetch.fetched_providers << "alpha"
        fresh = CrystalLLM::Models::ModelsDevFetch.new([models_dev("m", "alpha", %({"context_window": 99}))], true)

        CrystalLLM::Models.merge_with_existing(existing, fetch, fresh).first.context_window.should eq(99)
      end

      it "drops it once its provider no longer lists it either" do
        existing = [models_dev("dropped", "alpha")]
        fetch = CrystalLLM::Models::ProviderFetch.new
        fetch.models << registry_model("other", "alpha")
        fetch.fetched_providers << "alpha"

        merged = CrystalLLM::Models.merge_with_existing(existing, fetch, CrystalLLM::Models::ModelsDevFetch.new([] of CrystalLLM::Model, true))
        merged.map(&.id).should eq(["other"])
      end
    end
  end

  describe ".fetch_merged_models" do
    it "combines provider and models.dev fetches into one catalog, instrumented" do
      instrumenter = CaptureInstrumenter.new
      CrystalLLM.config.instrumenter = instrumenter
      CrystalLLM.config.model_registry_store = nil
      CrystalLLM::Provider.register(:alpha, SpecAlphaProvider)
      CrystalLLM::Provider.register(:beta, SpecBetaProvider)
      CrystalLLM.config.spec_alpha_api_key = "key"
      CrystalLLM.config.spec_beta_api_key = "key"
      SpecAlphaProvider.listing = IO::TimeoutError.new("timed out")
      SpecBetaProvider.listing = [registry_model("b1", "beta")]
      CrystalLLM::Models.models_dev_catalog_fetcher = catalog(%({"alpha": {"models": {"one": #{MODELS_DEV_ENTRY}}}}))

      models = capture_log { CrystalLLM.models.refresh_from_providers.should be(CrystalLLM.models) }

      CrystalLLM.models.find("b1").provider.should eq("beta")
      CrystalLLM.models.find("gpt-test-1").provider.should eq("alpha")
      CrystalLLM::Models.last_provider_failures.not_nil!.map(&.slug).should eq(["alpha"])
      name, payload = instrumenter.events.last
      name.should eq("models.refresh.crystal_llm")
      payload["remote_only"].should eq(false)
      payload["failed_providers"].should eq(["alpha"])
      payload["model_count"].should eq(CrystalLLM.models.all.size)
      models.should contain("Failed to fetch Alpha models")
    end
  end

  describe ".read_existing_models" do
    it "uses the instance when it already has models, the loaded registry otherwise" do
      CrystalLLM::Models.read_existing_models.should eq(CrystalLLM.models.all)
      CrystalLLM.models.load_from_json("/nonexistent/models.json")
      CrystalLLM::Models.read_existing_models.size.should be > 1000
    end
  end
end
