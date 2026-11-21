# ported from lib/ruby_llm/models.rb @ ruby_llm 2.2.3
require "json"
require "./models/aliases"
require "./models/lookup"
require "./models/registry"
require "./models/schema"

module CrystalLLM
  # A Models registry is the catalog of AI models CrystalLLM knows about,
  # including their capabilities, context windows, and pricing. The global
  # registry is available through `CrystalLLM.models`.
  #
  #     CrystalLLM.models.find "claude-sonnet-5"
  #     CrystalLLM.models.by_provider(:openai).chat_models
  #     CrystalLLM.models.refresh
  #
  # Filter methods return new Models instances, so calls chain. Models is
  # enumerable over its Model entries. Class-level calls such as `Models.find`
  # delegate to the global registry.
  #
  # Divergences from ruby_llm:
  # - The bundled models.json is compiled into the program rather than read
  #   from the library's directory at runtime.
  # - The hashes ruby_llm passes around during a refresh are the `ProviderFetch`
  #   and `ModelsDevFetch` records.
  # - `Models.reset!` clears the global registry, and `Models.published_source`
  #   / `Models.models_dev_catalog_fetcher` can be replaced, where ruby_llm's
  #   specs reach into instance variables and stub methods.
  class Models
    include Enumerable(Model)
    extend Enumerable(Model)
    include Lookup

    # :nodoc:
    MODELS_JSON = {{ read_file("#{__DIR__}/models.json") }}

    # :nodoc:
    MODELS_DEV_URL = "https://models.dev/api.json"
    # :nodoc:
    MODELS_DEV_INPUT_MODALITIES = %w[text image audio pdf video file]
    # :nodoc:
    MODELS_DEV_OUTPUT_MODALITIES = %w[text image audio video embeddings moderation rerank judgment]
    # First-party providers outrank the aggregators that resell their models.
    #
    # :nodoc:
    PROVIDER_PREFERENCE = %w[
      openai anthropic gemini deepseek mistral cohere typesafe perplexity xai moonshot minimax zai meta
      vertexai bedrock openrouter azure hetzner ollama_cloud ollama gpustack
    ]

    # A provider whose model list could not be fetched.
    record ProviderFailure, name : String, slug : String, error : Exception

    # A provider that answered with no models.
    record EmptyProvider, name : String, slug : String

    # What asking the configured providers for their models brought back.
    #
    # :nodoc:
    class ProviderFetch
      getter models = [] of Model
      getter fetched_providers = [] of String
      getter configured_names : Array(String)
      getter failed = [] of ProviderFailure
      getter empty = [] of EmptyProvider

      def initialize(@configured_names : Array(String) = [] of String)
      end
    end

    # What asking models.dev brought back; `fetched` is false when the
    # previous registry's entries stand in for it.
    #
    # :nodoc:
    record ModelsDevFetch, models : Array(Model), fetched : Bool

    @@instance : Models? = nil
    @@instance_lock = Mutex.new
    @@last_provider_failures : Array(ProviderFailure)? = nil

    # The providers whose model list could not be fetched during the last
    # refresh. Their previous models are kept, so an unreported failure
    # leaves stale entries behind.
    def self.last_provider_failures : Array(ProviderFailure)?
      @@last_provider_failures
    end

    # Where `refresh` reads the published catalog from.
    #
    # :nodoc:
    class_property published_source : Registry::PublishedSource = Registry::PublishedSource.new

    # Replaces the models.dev request, for specs and offline builds. When
    # nil, `fetch_models_dev_catalog` performs the request itself.
    #
    # :nodoc:
    class_property models_dev_catalog_fetcher : Proc(JSON::Any)? = nil

    # :nodoc:
    def self.instance : Models
      @@instance || @@instance_lock.synchronize { @@instance ||= new }
    end

    # Forgets the global registry, so the next use loads it again.
    #
    # :nodoc:
    def self.reset! : Nil
      @@instance_lock.synchronize { @@instance = nil }
      @@last_provider_failures = nil
    end

    # Class-level calls delegate to the global registry.

    def self.each(& : Model ->) : Nil
      instance.each { |model| yield model }
    end

    def self.all : Array(Model)
      instance.all
    end

    def self.listed : Array(Model)
      instance.listed
    end

    def self.unlisted : Array(Model)
      instance.unlisted
    end

    def self.find(model_id : String, *, provider : String | Symbol | Nil = nil, config : Configuration? = nil) : Model
      instance.find(model_id, provider: provider, config: config)
    end

    # :nodoc:
    def self.find_configured(model_id : String, *, provider : String | Symbol | Nil = nil,
                             config : Configuration? = nil) : Model
      instance.find_configured(model_id, provider: provider, config: config)
    end

    def self.chat_models : Models
      instance.chat_models
    end

    def self.embedding_models : Models
      instance.embedding_models
    end

    def self.audio_models : Models
      instance.audio_models
    end

    def self.image_models : Models
      instance.image_models
    end

    def self.by_family(family : String | Symbol) : Models
      instance.by_family(family)
    end

    def self.by_provider(provider : String | Symbol) : Models
      instance.by_provider(provider)
    end

    def self.load_from_json(file : String? = CrystalLLM.config.model_registry_file) : Models
      instance.load_from_json(file)
    end

    def self.load_from_store : Models
      instance.load_from_store
    end

    def self.save_to_json(file : String? = CrystalLLM.config.model_registry_file) : Models
      instance.save_to_json(file)
    end

    # The source file the compiled-in registry was read from.
    #
    # :nodoc:
    def self.bundled_registry_file : String
      {{ "#{__DIR__.id}/models.json" }}
    end

    # :nodoc:
    def self.load_models : Array(Model)
      base = models_from_store(CrystalLLM.config.model_registry_store) ||
             models_from_file(CrystalLLM.config.model_registry_file) ||
             models_from_bundle

      merge_models(models_from_provider_gems, base)
    end

    # The models of providers that ship their own catalog file.
    #
    # :nodoc:
    def self.models_from_provider_gems : Array(Model)
      Provider.model_registry_files.flat_map do |provider, file|
        (models_from_file(file) || [] of Model).select { |model| model.provider == provider }
      end
    end

    # :nodoc:
    def self.models_from_store(store : Registry::Store?) : Array(Model)?
      return nil unless store

      models = store.read
      return models unless models.empty?

      CrystalLLM.logger.debug { "Model registry store is empty, falling back to the registry file" }
      nil
    end

    # :nodoc:
    def self.models_from_file(file : String?) : Array(Model)?
      return nil unless file

      models = Registry.read(file)
      models unless models.nil? || models.empty?
    rescue e : ModelRegistryError
      CrystalLLM.logger.warn { "Ignoring invalid model registry file #{file}: #{e.message}" }
      nil
    end

    # :nodoc:
    def self.models_from_bundle : Array(Model)
      Registry.models_from_data(JSON.parse(MODELS_JSON), source: bundled_registry_file)
    end

    # :nodoc:
    def self.fetch_published_registry(*, etag : String? = nil) : Registry::PublishedSource::Result
      published_source.fetch(etag: etag)
    end

    # Refreshes the global model registry from the published catalog and
    # configured providers. Returns the global Models instance. See `#refresh`
    # for the *remote_only* option.
    def self.refresh(*, remote_only : Bool = false) : Models
      instance.refresh(remote_only: remote_only)
    end

    # :nodoc:
    def self.refresh_from_providers(*, remote_only : Bool = false) : Models
      instance.refresh_from_providers(remote_only: remote_only)
    end

    # Fetches and merges models directly from upstream provider APIs and
    # models.dev, for the registry builder.
    #
    # :nodoc:
    def self.fetch_merged_models(*, remote_only : Bool = false) : Array(Model)
      CrystalLLM.instrument("models.refresh.crystal_llm", remote_only: remote_only) do |payload|
        existing_models = read_existing_models

        provider_fetch = fetch_provider_models(remote_only: remote_only)
        record_provider_fetch(provider_fetch, payload)

        models_dev_fetch = fetch_models_dev_models(existing_models)
        log_models_dev_fetch(models_dev_fetch)

        merged_models = merge_with_existing(existing_models, provider_fetch, models_dev_fetch)
        payload["model_count"] = merged_models.size
        merged_models
      end
    end

    # :nodoc:
    def self.record_provider_fetch(provider_fetch : ProviderFetch, payload : Support::Instrumentation::Payload) : Nil
      @@last_provider_failures = provider_fetch.failed
      log_provider_fetch(provider_fetch)
      payload["failed_providers"] = provider_fetch.failed.map(&.slug)
    end

    # :nodoc:
    def self.fetch_provider_models(*, remote_only : Bool = true) : ProviderFetch
      config = CrystalLLM.config
      providers = remote_only ? Provider.configured_remote_providers(config) : Provider.configured_providers(config)
      providers = providers.reject { |provider| Provider.model_registry_files.has_key?(provider.slug) }
      result = ProviderFetch.new(providers.map(&.display_name))

      providers.each do |provider_class|
        begin
          models = provider_class.new(config).list_models
          if models.empty?
            result.empty << EmptyProvider.new(provider_class.display_name, provider_class.slug)
          else
            result.models.concat(models)
            result.fetched_providers << provider_class.slug
          end
        rescue e
          result.failed << ProviderFailure.new(provider_class.display_name, provider_class.slug, e)
        end
      end

      result
    end

    # Resolves a model id to its registry entry and a provider instance.
    # With *operation*, a provider that does not need a model for that
    # operation resolves to `{nil, provider}`.
    #
    # :nodoc:
    def self.resolve(model_id : String?, *, provider : String | Symbol | Nil = nil,
                     assume_model_exists : Bool = false, config : Configuration? = nil,
                     operation : String | Symbol | Nil = nil,
                     default_model : String? = nil) : {Model?, Provider}
      config ||= CrystalLLM.config
      provider = provider.try(&.to_s)
      provider_class = provider ? Provider.providers[provider]? : nil
      if operation && provider_class && !provider_class.model_required?(operation: operation.to_s)
        raise ArgumentError.new("#{operation} does not accept a model") unless model_id.nil?

        return {nil, provider_class.new(config)}
      end
      model_id ||= default_model
      if model_id.nil?
        # ruby_llm looks nil up like any other id, and finds nothing.
        raise ModelNotFoundError.new(
          "Unknown model: nil. If the model exists at the provider, refresh the registry with " \
          "`CrystalLLM.models.refresh`."
        )
      end
      assume_model_exists = true if provider_class.try(&.local?) || provider_class.try(&.assume_models_exist?)

      if assume_model_exists
        raise ArgumentError.new("Provider must be specified if assume_model_exists is true") unless provider

        provider_class ||= Provider.resolve!(provider)

        model = begin
          Models.find(model_id, provider: provider, config: config)
        rescue ModelNotFoundError
          nil
        end

        model ||= Model.default(model_id, provider_class.slug)
      else
        model = Models.find_configured(model_id, provider: provider, config: config)
        provider_class = Provider.resolve!(model.provider)
      end
      {model, provider_class.new(config)}
    end

    # :nodoc:
    def self.fetch_models_dev_models(existing_models : Array(Model)) : ModelsDevFetch
      CrystalLLM.logger.info { "Fetching models from models.dev API..." }

      ModelsDevFetch.new(parse_models_dev_catalog(fetch_models_dev_catalog), true)
    rescue e
      CrystalLLM.logger.warn { "Failed to fetch models.dev (#{e.class}: #{e.message}). Keeping existing." }
      ModelsDevFetch.new(existing_models.select { |model| models_dev_sourced?(model) }, false)
    end

    # The models.dev catalog, parsed.
    #
    # TODO(2.0 port): needs Transport::Connection — ruby_llm requests
    # `Transport::Connection.basic.get("https://models.dev/api.json")` and
    # parses the JSON body. Implement the request here once the transport is
    # ported; until then, only `models_dev_catalog_fetcher` supplies a catalog.
    #
    # :nodoc:
    def self.fetch_models_dev_catalog : JSON::Any
      if fetcher = models_dev_catalog_fetcher
        return fetcher.call
      end

      raise NotImplementedError.new("fetching #{MODELS_DEV_URL} (transport not ported yet)")
    end

    # An answer CrystalLLM cannot read a single model out of is no answer:
    # only a catalog carrying models may overrule what the registry holds.
    #
    # :nodoc:
    def self.parse_models_dev_catalog(body : JSON::Any) : Array(Model)
      catalog = body.as_h?
      unless catalog
        raise ModelRegistryError.new("models.dev returned #{body.raw.class} instead of a catalog")
      end

      slugs = models_dev_provider_slugs
      models = catalog.flat_map do |provider_key, data|
        models_dev_provider_models(provider_key, data, slugs[provider_key]?)
      end
      if models.empty?
        raise ModelRegistryError.new("models.dev returned no models CrystalLLM knows a provider for")
      end

      models
    end

    # Each models.dev provider id, mapped to the slug of the provider that
    # claims it.
    #
    # :nodoc:
    def self.models_dev_provider_slugs : Hash(String, String)
      slugs = {} of String => String
      Provider.providers.each do |slug, provider|
        provider.models_dev_provider_ids.each { |id| slugs[id] ||= slug }
      end
      slugs
    end

    # :nodoc:
    def self.models_dev_provider_models(provider_key : String, provider_data : JSON::Any,
                                        provider_slug : String?) : Array(Model)
      return [] of Model unless provider_slug

      entries = provider_data.as_h?.try(&.["models"]?).try(&.as_h?) || {} of String => JSON::Any
      entries.values.compact_map do |model_data|
        attributes = models_dev_model_attributes(model_data.as_h, provider_slug, provider_key)
        # An entry without an id cannot be registered.
        next if Support::JSONValue.string?(attributes["id"]?).nil?

        Model.new(attributes)
      end
    end

    # :nodoc:
    def self.read_existing_models : Array(Model)
      existing_models = instance.all
      existing_models.empty? ? load_models : existing_models
    end

    # :nodoc:
    def self.log_provider_fetch(provider_fetch : ProviderFetch) : Nil
      CrystalLLM.logger.info { "Fetching models from providers: #{provider_fetch.configured_names.join(", ")}" }
      provider_fetch.failed.each do |failure|
        CrystalLLM.logger.warn do
          "Failed to fetch #{failure.name} models (#{failure.error.class}: #{failure.error.message}). " \
          "Keeping existing."
        end
      end
      provider_fetch.empty.each do |provider|
        CrystalLLM.logger.warn { "#{provider.name} listed no models. Keeping existing." }
      end
    end

    # :nodoc:
    def self.log_models_dev_fetch(models_dev_fetch : ModelsDevFetch) : Nil
      return if models_dev_fetch.fetched

      CrystalLLM.logger.warn { "Using cached models.dev data due to fetch failure." }
    end

    # :nodoc:
    def self.merge_with_existing(existing_models : Array(Model), provider_fetch : ProviderFetch,
                                 models_dev_fetch : ModelsDevFetch) : Array(Model)
      preserved_models = existing_models.reject do |model|
        provider_fetch.fetched_providers.includes?(model.provider)
      end

      provider_models = provider_fetch.models + preserved_models
      models_dev_models = models_dev_fetch.models
      if models_dev_fetch.fetched
        models_dev_models += models_dev_gaps(existing_models, provider_fetch.models, models_dev_models)
      end
      merge_models(provider_models, models_dev_models)
    end

    # The models.dev entries of the previous registry that a provider still
    # lists but models.dev has dropped.
    #
    # :nodoc:
    def self.models_dev_gaps(existing_models : Array(Model), listed_models : Array(Model),
                             models_dev_models : Array(Model)) : Array(Model)
      models_dev_by_key = index_by_key(models_dev_models)
      listed_by_key = index_by_key(listed_models)

      existing_models.select do |model|
        next false unless models_dev_sourced?(model)

        key = "#{model.provider}:#{model.id}"
        listed = listed_by_key[key]?
        next false if listed.nil? || find_models_dev_model(key, models_dev_by_key, listed)

        CrystalLLM.logger.warn { "kept from the previous registry: #{key} (missing from models.dev)" }
        true
      end
    end

    # :nodoc:
    def self.merge_models(provider_models : Array(Model), models_dev_models : Array(Model)) : Array(Model)
      models_dev_by_key = index_by_key(models_dev_models)
      provider_by_key = index_by_key(provider_models)
      provider_by_alias = index_provider_aliases(provider_models)

      all_keys = models_dev_by_key.keys | provider_by_key.keys

      models = all_keys.compact_map do |key|
        provider_model = provider_by_key[key]? || provider_by_alias[key]?
        models_dev_model = find_models_dev_model(key, models_dev_by_key, provider_model)

        if models_dev_model && provider_model
          add_provider_metadata(models_dev_model, provider_model)
        elsif models_dev_model
          models_dev_model
        elsif provider_model
          augment_model_capabilities(provider_model)
        end
      end

      models.sort_by! { |model| {model.provider, model.id} }
    end

    # :nodoc:
    def self.find_models_dev_model(key : String, models_dev_by_key : Hash(String, Model),
                                   provider_model : Model? = nil) : Model?
      if model = models_dev_by_key[key]?
        return model
      end

      provider, model_id = key.split(':', 2)
      Provider.resolve(provider).try(&.models_dev_alias(model_id, models_dev_by_key, provider_model))
    end

    # :nodoc:
    def self.index_by_key(models : Array(Model)) : Hash(String, Model)
      models.to_h { |model| {"#{model.provider}:#{model.id}", model} }
    end

    # :nodoc:
    def self.index_provider_aliases(models : Array(Model)) : Hash(String, Model)
      aliases = {} of String => Model
      models.each do |model|
        Support::JSONValue.strings(model.metadata["aliases"]?).each do |alias_id|
          aliases["#{model.provider}:#{alias_id}"] ||= model
        end
      end
      aliases
    end

    # A models.dev entry, with whatever it leaves blank filled in from the
    # provider's own listing.
    #
    # :nodoc:
    def self.add_provider_metadata(models_dev_model : Model, provider_model : Model) : Model
      data = models_dev_model.to_h
      listed = provider_model.to_h
      %w[name family created_at context_window max_output_tokens knowledge_cutoff modalities].each do |field|
        data[field] = listed[field] if blank_value?(data[field]?)
      end
      if models_dev_model.type == "chat" && provider_model.type != "chat"
        data["modalities"] = listed["modalities"]
      end
      data["pricing"] = JSON::Any.new(
        Support::Utils.deep_merge(provider_model.registry_pricing.to_h,
          data["pricing"]?.try(&.as_h?) || {} of String => JSON::Any)
      )
      data["metadata"] = JSON::Any.new(
        provider_model.metadata.merge(data["metadata"]?.try(&.as_h?) || {} of String => JSON::Any)
      )
      data["capabilities"] = Support::JSONValue.from(
        merge_capabilities(models_dev_model, provider_model, modalities_of(data))
      )
      normalize_embedding_modalities(data)
      Model.new(data)
    end

    # :nodoc:
    def self.merge_capabilities(models_dev_model : Model, provider_model : Model,
                                modalities : Hash(String, JSON::Any)) : Array(String)
      denied = models_dev_reported_capabilities(models_dev_model) - models_dev_model.capabilities
      reported = (models_dev_model.capabilities + provider_model.capabilities).uniq - denied
      augment_capabilities(provider_model.provider, reported, provider_model.id, modalities)
    end

    # :nodoc:
    def self.augment_model_capabilities(model : Model) : Model
      capabilities = augment_capabilities(model.provider, model.capabilities, model.id, model.modalities.to_h)
      return model if capabilities == model.capabilities

      Model.new(model.to_h.merge({"capabilities" => Support::JSONValue.from(capabilities)}))
    end

    # :nodoc:
    def self.augment_capabilities(provider_slug : String, capabilities : Array(String), model_id : String?,
                                  modalities : Hash(String, JSON::Any)) : Array(String)
      augmenter = Provider.resolve(provider_slug).try(&.capabilities)
      return capabilities unless augmenter

      augmenter.augment(capabilities, model_id: model_id, modalities: modalities)
    end

    # models.dev leaves a field out where it has no opinion, so only the
    # capabilities it reports on can overrule what a provider claims.
    #
    # :nodoc:
    def self.models_dev_reported_capabilities(models_dev_model : Model) : Array(String)
      metadata = models_dev_model.metadata
      reported = [] of String
      reported << "function_calling" if Support::JSONValue.presence(metadata["tool_call"]?)
      reported << "structured_output" if Support::JSONValue.presence(metadata["structured_output"]?)
      if Support::JSONValue.presence(metadata["reasoning"]?) || Support::JSONValue.presence(metadata["reasoning_options"]?)
        reported << "reasoning"
      end
      reported << "vision" unless models_dev_model.modalities.input.empty?
      reported
    end

    # :nodoc:
    def self.normalize_embedding_modalities(data : Hash(String, JSON::Any)) : Nil
      return unless Support::JSONValue.string?(data["id"]?).to_s.includes?("embedding")

      modalities = modalities_of(data).dup
      if Support::JSONValue.strings(modalities["input"]?).empty?
        modalities["input"] = Support::JSONValue.from(["text"])
      end
      modalities["output"] = Support::JSONValue.from(["embeddings"])
      data["modalities"] = JSON::Any.new(modalities)
    end

    # :nodoc:
    def self.blank_value?(value : JSON::Any?) : Bool
      case raw = value.try(&.raw)
      when Nil    then true
      when String then raw.empty?
      when Array  then raw.empty?
      when Hash   then raw.empty? || raw.values.all? { |nested| blank_value?(nested) }
      else             false
      end
    end

    # :nodoc:
    def self.models_dev_model_attributes(model_data : Hash(String, JSON::Any), provider_slug : String,
                                         provider_key : String) : Hash(String, JSON::Any)
      modalities = normalize_models_dev_modalities(model_data["modalities"]?)
      capabilities = models_dev_capabilities(model_data, modalities, provider_slug)

      created_date = [model_data["release_date"]?, model_data["last_updated"]?]
        .compact_map { |value| Support::JSONValue.string?(value) }
        .find { |value| !value.strip.empty? }
      limit = model_data["limit"]?.try(&.as_h?)

      data = {} of String => JSON::Any
      data["id"] = JSON::Any.new(models_dev_model_id(Support::JSONValue.string?(model_data["id"]?), provider_slug))
      data["name"] = Support::JSONValue.presence(model_data["name"]?) || model_data["id"]? || JSON::Any.new(nil)
      data["provider"] = JSON::Any.new(provider_slug)
      data["family"] = model_data["family"]? || JSON::Any.new(nil)
      data["created_at"] = JSON::Any.new(Support::Utils.iso_date_prefix_to_utc_midnight_string(created_date))
      data["context_window"] = limit.try(&.["context"]?) || JSON::Any.new(nil)
      data["max_output_tokens"] = limit.try(&.["output"]?) || JSON::Any.new(nil)
      data["knowledge_cutoff"] = JSON::Any.new(normalize_models_dev_knowledge(model_data["knowledge"]?))
      data["modalities"] = JSON::Any.new(modalities)
      data["capabilities"] = Support::JSONValue.from(capabilities)
      data["pricing"] = JSON::Any.new(models_dev_pricing(model_data["cost"]?.try(&.as_h?)))
      data["metadata"] = JSON::Any.new(models_dev_metadata(model_data, provider_key))

      normalize_embedding_modalities(data)
      data
    end

    # :nodoc:
    def self.models_dev_model_id(id : String?, provider_slug : String) : String?
      return nil if id.nil?

      provider = Provider.resolve(provider_slug)
      provider ? provider.models_dev_model_id(id) : id
    end

    # :nodoc:
    def self.models_dev_capabilities(model_data : Hash(String, JSON::Any), modalities : Hash(String, JSON::Any),
                                     provider_slug : String) : Array(String)
      input = Support::JSONValue.strings(modalities["input"]?)
      capabilities = [] of String
      capabilities << "function_calling" if Support::JSONValue.truthy?(model_data["tool_call"]?)
      capabilities << "structured_output" if Support::JSONValue.truthy?(model_data["structured_output"]?)
      if Support::JSONValue.truthy?(model_data["reasoning"]?) || Support::JSONValue.truthy?(model_data["reasoning_options"]?)
        capabilities << "reasoning"
      end
      capabilities << "vision" if input.any? { |modality| %w[image video pdf].includes?(modality) }
      capabilities << "video" if input.includes?("video")
      augment_capabilities(provider_slug, capabilities.uniq, Support::JSONValue.string?(model_data["id"]?), modalities)
    end

    # :nodoc:
    def self.models_dev_pricing(cost : Hash(String, JSON::Any)?) : Hash(String, JSON::Any)
      pricing = {} of String => JSON::Any
      return pricing unless cost

      text_standard = compact_rates(cost, {
        "input_per_million"             => "input",
        "output_per_million"            => "output",
        "cache_read_input_per_million"  => "cache_read",
        "cache_write_input_per_million" => "cache_write",
        "reasoning_output_per_million"  => "reasoning",
      })
      audio_standard = compact_rates(cost, {
        "input_per_million"  => "input_audio",
        "output_per_million" => "output_audio",
      })

      if text_tokens = models_dev_text_tokens_pricing(text_standard, cost)
        pricing["text_tokens"] = JSON::Any.new(text_tokens)
      end
      unless audio_standard.empty?
        pricing["audio_tokens"] = JSON::Any.new({"standard" => JSON::Any.new(audio_standard)})
      end
      pricing.merge(models_dev_unit_pricing(cost))
    end

    # :nodoc:
    def self.models_dev_unit_pricing(cost : Hash(String, JSON::Any)) : Hash(String, JSON::Any)
      pricing = {} of String => JSON::Any
      %w[characters audio_seconds search_units].each do |unit|
        price = Support::JSONValue.presence(cost[unit]?)
        next unless price

        pricing[unit] = JSON::Any.new({"standard" => JSON::Any.new({"input_per_million" => price})})
      end
      pricing
    end

    # :nodoc:
    def self.models_dev_text_tokens_pricing(text_standard : Hash(String, JSON::Any),
                                            cost : Hash(String, JSON::Any)) : Hash(String, JSON::Any)?
      long_context, threshold = Model::PricingCategory.long_context_from_cost(cost)

      return nil if text_standard.empty? && long_context.nil?

      text_tokens = {} of String => JSON::Any
      text_tokens["standard"] = JSON::Any.new(text_standard) unless text_standard.empty?
      if long_context
        text_tokens["long_context"] = JSON::Any.new(long_context)
        text_tokens["long_context_threshold"] = JSON::Any.new(threshold) if threshold
      end
      text_tokens
    end

    # :nodoc:
    def self.models_dev_metadata(model_data : Hash(String, JSON::Any), provider_key : String) : Hash(String, JSON::Any)
      metadata = {} of String => JSON::Any
      metadata["source"] = JSON::Any.new("models.dev")
      metadata["provider_id"] = JSON::Any.new(provider_key)
      %w[
        open_weights attachment temperature last_updated status interleaved tool_call structured_output
        reasoning reasoning_options cost limit knowledge
      ].each do |key|
        value = Support::JSONValue.presence(model_data[key]?)
        metadata[key] = value if value
      end
      metadata
    end

    # :nodoc:
    def self.normalize_models_dev_modalities(modalities : JSON::Any?) : Hash(String, JSON::Any)
      data = modalities.try(&.as_h?)
      input = data ? Support::JSONValue.strings(data["input"]?) & MODELS_DEV_INPUT_MODALITIES : [] of String
      output = data ? Support::JSONValue.strings(data["output"]?) & MODELS_DEV_OUTPUT_MODALITIES : [] of String
      {"input" => Support::JSONValue.from(input), "output" => Support::JSONValue.from(output)}
    end

    # :nodoc:
    def self.normalize_models_dev_knowledge(value : JSON::Any?) : String?
      Support::Utils.to_date(value).try(&.to_s("%Y-%m-%d"))
    rescue ArgumentError
      nil
    end

    private def self.models_dev_sourced?(model : Model) : Bool
      model.metadata["source"]?.try(&.as_s?) == "models.dev"
    end

    private def self.modalities_of(data : Hash(String, JSON::Any)) : Hash(String, JSON::Any)
      data["modalities"]?.try(&.as_h?) || {} of String => JSON::Any
    end

    private def self.compact_rates(cost : Hash(String, JSON::Any), names : Hash(String, String)) : Hash(String, JSON::Any)
      rates = {} of String => JSON::Any
      names.each do |attribute, key|
        value = Support::JSONValue.presence(cost[key]?)
        rates[attribute] = value if value
      end
      rates
    end

    @models : Array(Model)
    @model_index : {Array(Model), Hash(String, Array(Model))}? = nil

    # :nodoc:
    def initialize(models : Array(Model)? = nil)
      @models = (models || self.class.load_models).dup
    end

    # Replaces the models in this registry with those read from the JSON
    # *file*. The default is the configured
    # `CrystalLLM.config.model_registry_file`. A missing or invalid file falls
    # back to the bundled registry.
    def load_from_json(file : String? = CrystalLLM.config.model_registry_file) : self
      replace_models(self.class.models_from_file(file) || self.class.models_from_bundle)
      self
    end

    # Replaces the models in this registry with entries from the configured
    # model-registry store.
    def load_from_store : self
      store = CrystalLLM.config.model_registry_store
      raise ModelRegistryError.new("No model registry store is configured") unless store

      replace_models(store.read)
      self
    end

    # Exports this registry to *file* as pretty-printed JSON. The default is
    # the configured `CrystalLLM.config.model_registry_file`. A regular
    # `refresh` already persists to the active registry store.
    #
    #     CrystalLLM.models.save_to_json("/tmp/models.json")
    def save_to_json(file : String? = CrystalLLM.config.model_registry_file) : self
      Registry::FileStore.new(file.to_s).write(all)
      self
    end

    # Returns an array of the Model entries the configured provider still
    # lists. Models it has stopped listing are left out; `find` still
    # resolves them, and `unlisted` reports them.
    def all : Array(Model)
      all_including_unlisted.reject(&.unlisted?)
    end

    # Returns an array of the Model entries the configured provider has
    # stopped listing. Only a store that keeps them ever reports one.
    #
    #     CrystalLLM.models.unlisted.map(&.id)
    def unlisted : Array(Model)
      all_including_unlisted.select(&.unlisted?)
    end

    # Returns an array of the Model entries the configured provider still
    # lists. Reads the same as `all`, which already excludes the rest.
    def listed : Array(Model)
      all
    end

    # :nodoc:
    def all_including_unlisted : Array(Model)
      @models
    end

    # Yields each Model in the registry.
    #
    #     CrystalLLM.models.each { |model| puts model.id }
    def each(& : Model ->) : Nil
      all.each { |model| yield model }
    end

    # Returns the Model matching *model_id*, resolving aliases along the way.
    # Without *provider*, picks the preferred provider that carries the
    # model, first-party providers before aggregators. Raises
    # `CrystalLLM::ModelNotFoundError` if no model matches.
    #
    #     CrystalLLM.models.find "gpt-6.1-sol"
    #     CrystalLLM.models.find "claude-sonnet-5", provider: :bedrock
    def find(model_id : String, *, provider : String | Symbol | Nil = nil, config : Configuration? = nil) : Model
      if provider
        find_with_provider(model_id, provider.to_s, config)
      else
        find_without_provider(model_id)
      end
    end

    # Like `find`, but without *provider* it prefers the providers that are
    # configured.
    #
    # :nodoc:
    def find_configured(model_id : String, *, provider : String | Symbol | Nil = nil,
                        config : Configuration? = nil) : Model
      return find_with_provider(model_id, provider.to_s, config) if provider

      find_on_configured_providers(model_id, config || CrystalLLM.config)
    end

    # Returns a new Models registry containing only chat models.
    def chat_models : Models
      select_models { |model| model.type == "chat" }
    end

    # Returns a new Models registry containing only embedding models.
    def embedding_models : Models
      select_models { |model| model.type == "embedding" || model.modalities.output.includes?("embeddings") }
    end

    # Returns a new Models registry containing only models with audio output.
    def audio_models : Models
      select_models { |model| model.type == "audio" || model.modalities.output.includes?("audio") }
    end

    # Returns a new Models registry containing only models with image output.
    def image_models : Models
      select_models { |model| model.type == "image" || model.modalities.output.includes?("image") }
    end

    # Returns a new Models registry containing only models in *family*.
    def by_family(family : String | Symbol) : Models
      select_models { |model| model.family == family.to_s }
    end

    # Returns a new Models registry containing only models from *provider*.
    #
    #     CrystalLLM.models.by_provider(:openai).select(&.supports?(:vision))
    def by_provider(provider : String | Symbol) : Models
      select_models { |model| model.provider == provider.to_s }
    end

    # Replaces the registry with the latest published catalog, merged with
    # models discovered from configured providers. The result is saved to the
    # platform cache, or to the configured store. Pass `remote_only: true` to
    # skip local providers such as Ollama and GPUStack. Returns self.
    #
    # Raises ModelRegistryError when the catalog cannot be fetched or the
    # result cannot be persisted, leaving the current registry unchanged.
    #
    #     CrystalLLM.models.refresh
    #     CrystalLLM.models.refresh(remote_only: true).chat_models
    def refresh(*, remote_only : Bool = false) : self
      CrystalLLM.instrument("models.refresh.crystal_llm", remote_only: remote_only) do |payload|
        published = fetch_published_models
        published_models = published.models || [] of Model
        main_models = merge_discovered_models(published_models, payload, remote_only: remote_only)
        merged_models = self.class.merge_models(self.class.models_from_provider_gems, main_models)
        persisted_models = CrystalLLM.config.model_registry_store ? merged_models : main_models
        persist_registry!(persisted_models, published: published)
        replace_models(stored_models || merged_models)
        payload["model_count"] = all.size
        payload["not_modified"] = published.not_modified
        nil
      end
      self
    end

    # :nodoc:
    def refresh_from_providers(*, remote_only : Bool = false) : self
      replace_models(self.class.fetch_merged_models(remote_only: remote_only))
      self
    end

    # :nodoc:
    def resolve(model_id : String?, *, provider : String | Symbol | Nil = nil, assume_model_exists : Bool = false,
                config : Configuration? = nil) : {Model?, Provider}
      self.class.resolve(model_id, provider: provider, assume_model_exists: assume_model_exists, config: config)
    end

    private def replace_models(models : Array(Model)) : Nil
      @models = models.dup
      @model_index = nil
    end

    # Filters keep the unlisted entries so `find` and `unlisted` still see
    # them after a chain such as `by_provider(:openai).unlisted`.
    private def select_models(& : Model -> Bool) : Models
      Models.new(all_including_unlisted.select { |model| yield model })
    end

    private def file_store : Registry::FileStore?
      return nil if CrystalLLM.config.model_registry_store

      CrystalLLM.config.model_registry_file.try { |file| Registry::FileStore.new(file) }
    end

    # The ETag identifies the published catalog, not the merged registry, so
    # it may only be sent while the catalog it stands for is still on disk.
    private def published_store : Registry::FileStore?
      file_store.try { |file| Registry::FileStore.new("#{file.path}.published.json") }
    end

    private def fetch_published_models : Registry::PublishedSource::Result
      cached = published_catalog
      result = self.class.fetch_published_registry(etag: cached ? file_store.try(&.etag) : nil)
      result.models ||= cached
      result.models ? result : self.class.fetch_published_registry
    end

    private def published_catalog : Array(Model)?
      models = published_store.try(&.read)
      models unless models.nil? || models.empty?
    rescue ModelRegistryError
      nil
    end

    private def merge_discovered_models(published : Array(Model), payload : Support::Instrumentation::Payload, *,
                                        remote_only : Bool) : Array(Model)
      provider_fetch = self.class.fetch_provider_models(remote_only: remote_only)
      self.class.record_provider_fetch(provider_fetch, payload)
      preserved = preserved_providers(provider_fetch, published)
      preserved_models = all.select { |model| preserved.includes?(model.provider) }
      self.class.merge_models(provider_fetch.models + preserved_models, published)
    end

    # A provider that answered replaces its own models and the published
    # catalog replaces what it covers. Everything else survives the refresh,
    # including the local providers a remote_only run never asks.
    private def preserved_providers(provider_fetch : ProviderFetch, published : Array(Model)) : Array(String)
      failed = provider_fetch.failed.map(&.slug)
      covered = provider_fetch.fetched_providers + published.map(&.provider)
      provider_gems = Provider.model_registry_files.keys
      failed | (all.map(&.provider).uniq - covered - provider_gems)
    end

    private def persist_registry!(models : Array(Model), *, published : Registry::PublishedSource::Result) : Nil
      store = CrystalLLM.config.model_registry_store
      file = nil
      begin
        if store
          unless store.responds_to?(:write)
            raise ModelRegistryError.new("Model registry store #{store.class} is read-only")
          end

          store.write(Models.new(models))
          return
        end

        file = file_store
        raise ModelRegistryError.new("No writable model registry store is configured") unless file

        write_published_catalog(published)
        file.write(models, etag: published.etag)
      rescue e : ModelRegistryError
        raise e
      rescue e
        destination = store_description(store) || file.try(&.path) || "the configured store"
        raise ModelRegistryError.new("Could not save the model registry to #{destination}: #{e.message}")
      end
    end

    # A store keeps entries the merge dropped, such as unlisted rows an
    # application still references, so its answer wins over the merge.
    private def stored_models : Array(Model)?
      store = CrystalLLM.config.model_registry_store
      return nil unless store

      models = store.read
      models unless models.empty?
    rescue e
      CrystalLLM.logger.debug { "Could not re-read the model registry store: #{e.message}" }
      nil
    end

    private def write_published_catalog(published : Registry::PublishedSource::Result) : Nil
      return if published.not_modified

      models = published.models
      published_store.try(&.write(models)) if models
    end

    private def store_description(store : Registry::Store?) : String?
      return nil unless store

      store.responds_to?(:description) ? store.description : store.class.name
    end
  end
end
