# ported from lib/ruby_llm/model.rb @ ruby_llm 2.3.0
require "json"
require "./model/modalities"
require "./model/pricing_tier"
require "./model/pricing_category"
require "./model/pricing"
require "./model/price_override"

module CrystalLLM
  # A Model describes one entry in the model registry: the model's identity,
  # capabilities, modalities, pricing, and provider metadata. Instances come
  # from the registry through `CrystalLLM.models` and from `Chat#model`.
  #
  #     model = CrystalLLM.models.find("gpt-6.1-sol")
  #     model.name               # => "GPT-6.1 Sol"
  #     model.provider           # => "openai"
  #     model.context_window     # => 1050000
  #     model.supports?(:vision) # => true
  #
  # Divergences from ruby_llm:
  # - Registry data is a String-keyed `Hash(String, JSON::Any)`, so `metadata`,
  #   `reasoning_options`, and `to_h` have String keys.
  # - `id` and `provider` are non-nil Strings: an entry without them raises
  #   ArgumentError (ruby_llm builds it with nil and filters it out later).
  # - `type` returns a String ("chat", "embedding", ...).
  # - `knowledge_cutoff` is a Time at UTC midnight (Crystal has no Date).
  # - `Model.build` is a keyword constructor for callers holding typed values.
  class Model
    include Support::Inspectable

    # The provider's identifier for the model, e.g. "gpt-6.1-sol".
    getter id : String

    # The human-readable model name, e.g. "GPT-6.1 Sol".
    getter name : String?

    # The provider slug, e.g. "openai".
    getter provider : String

    # The model family, e.g. "gpt", or nil.
    getter family : String?

    # The model's release timestamp as a UTC Time, or nil.
    getter created_at : Time?

    # The maximum number of input tokens the model accepts, or nil.
    getter context_window : Int64?

    # The maximum number of tokens the model can generate, or nil.
    getter max_output_tokens : Int64?

    # The model's training data cutoff as a date, or nil.
    getter knowledge_cutoff : Time?

    # The supported input and output modalities.
    #
    #     model.modalities.input  # => ["text", "image", "pdf"]
    #     model.modalities.output # => ["text"]
    getter modalities : Modalities

    # The model's capability names, e.g. `["function_calling", "streaming"]`.
    getter capabilities : Array(String)

    # Provider-specific metadata.
    getter metadata : Hash(String, JSON::Any)

    # The time the configured provider stopped listing the model, as a UTC
    # Time, or nil while the provider still lists it. Only a store that keeps
    # unlisted entries sets it.
    getter unlisted_at : Time?

    # :nodoc:
    getter reasoning_options : Array(Hash(String, JSON::Any))

    @pricing : Pricing
    @pricing_data : Hash(String, JSON::Any)
    @priced : {Configuration, Int32, Pricing}? = nil

    # The model's pricing, in USD per million tokens. Prices set with
    # `Configuration#price` replace the registry's.
    def pricing : Pricing
      config = CrystalLLM.config
      revision = config.revision
      prices = config.prices
      return @pricing if prices.empty?

      priced = @priced
      return priced[2] if priced && priced[0].same?(config) && priced[1] == revision

      override = configured_prices(prices)
      pricing = override.empty? ? @pricing : Pricing.new(PriceOverride.apply(@pricing_data, override))
      @priced = {config, revision, pricing}
      pricing
    end

    # The registry's own pricing, whatever `Configuration#price` set.
    #
    # :nodoc:
    def registry_pricing : Pricing
      @pricing
    end

    # :nodoc:
    def configured_prices? : Bool
      !configured_prices(CrystalLLM.config.prices).empty?
    end

    # A model with assumed capabilities, for an id the registry does not list.
    #
    # :nodoc:
    def self.default(model_id : String, provider : String) : Model
      build(
        id: model_id,
        name: model_id.tr("-", " ").capitalize,
        provider: provider,
        capabilities: %w[function_calling streaming vision structured_output],
        modalities: Modalities.new(input: %w[text image], output: %w[text]),
        metadata: {"warning" => JSON::Any.new("Assuming model exists, capabilities may not be accurate")}
      )
    end

    # Crystal-only keyword constructor, for callers that hold typed values
    # rather than registry data. Builds the registry Hash and goes through
    # `new`, so every normalization applies.
    def self.build(*, id : String, provider : String, name : String? = nil, family : String? = nil,
                   created_at : Time | String | Nil = nil, context_window : Int? = nil,
                   max_output_tokens : Int? = nil, knowledge_cutoff : Time | String | Nil = nil,
                   modalities : Modalities? = nil, capabilities : Array(String) = [] of String,
                   pricing : Hash(String, JSON::Any)? = nil, metadata : Hash(String, JSON::Any)? = nil,
                   unlisted_at : Time | String | Nil = nil,
                   reasoning_options : Array(Hash(String, JSON::Any))? = nil) : Model
      data = {} of String => JSON::Any
      data["id"] = JSON::Any.new(id)
      data["name"] = JSON::Any.new(name)
      data["provider"] = JSON::Any.new(provider)
      data["family"] = JSON::Any.new(family)
      data["created_at"] = JSON::Any.new(time_text(created_at))
      data["context_window"] = JSON::Any.new(context_window.try(&.to_i64))
      data["max_output_tokens"] = JSON::Any.new(max_output_tokens.try(&.to_i64))
      data["knowledge_cutoff"] = JSON::Any.new(date_text(knowledge_cutoff))
      data["modalities"] = JSON::Any.new(modalities.to_h) if modalities
      data["capabilities"] = Support::JSONValue.from(capabilities)
      data["pricing"] = JSON::Any.new(pricing) if pricing
      data["metadata"] = JSON::Any.new(metadata) if metadata
      data["unlisted_at"] = JSON::Any.new(time_text(unlisted_at)) if unlisted_at
      if reasoning_options
        data["reasoning_options"] = JSON::Any.new(reasoning_options.map { |option| JSON::Any.new(option) })
      end
      new(data)
    end

    # :nodoc:
    def initialize(data : Hash(String, JSON::Any))
      @id = Support::JSONValue.string?(data["id"]?) || raise ArgumentError.new("A model needs an id")
      @name = Support::JSONValue.string?(data["name"]?)
      @provider = Support::JSONValue.string?(data["provider"]?) ||
                  raise ArgumentError.new("Model #{@id.inspect} needs a provider")
      @family = Support::JSONValue.string?(data["family"]?)
      @created_at = Support::Utils.to_time(data["created_at"]?).try(&.to_utc)
      @context_window = Support::JSONValue.integer?(data["context_window"]?)
      @max_output_tokens = Support::JSONValue.integer?(data["max_output_tokens"]?)
      @knowledge_cutoff = Support::Utils.to_date(data["knowledge_cutoff"]?)
      @modalities = Modalities.new(data["modalities"]?.try(&.as_h?) || {} of String => JSON::Any)
      @capabilities = Support::JSONValue.strings(data["capabilities"]?)
      # A copy: reasoning options are rewritten into it below, and the caller
      # may still hold the Hash it was read from.
      @metadata = (data["metadata"]?.try(&.as_h?) || {} of String => JSON::Any).dup
      @unlisted_at = Support::Utils.to_time(data["unlisted_at"]?).try(&.to_utc)
      @pricing_data = pricing_data_with_long_context(data["pricing"]?.try(&.as_h?) || {} of String => JSON::Any)
      @pricing = Pricing.new(@pricing_data)
      @reasoning_options = normalize_reasoning_options(reasoning_options_from(data))
      store_reasoning_options_metadata
    end

    # Returns whether `capabilities` includes *capability*, given as a String
    # or Symbol.
    #
    #     model.supports?(:function_calling) # => true
    def supports?(capability : String | Symbol) : Bool
      capabilities.includes?(capability.to_s)
    end

    # Returns whether the configured provider has stopped listing the model.
    # An unlisted model is kept only because application records still
    # reference it, and it may already be failing at the provider.
    def unlisted? : Bool
      !unlisted_at.nil?
    end

    # Returns the date the provider stops serving the model, as a Time at UTC
    # midnight, or nil when the provider has announced none or the registry
    # holds a value that is not a date.
    #
    #     CrystalLLM.models.find("gpt-5-mini").shutdown_date # => 2026-12-11 00:00:00 UTC
    def shutdown_date : Time?
      Support::Utils.to_date(metadata["shutdown_date"]?)
    rescue ArgumentError
      nil
    end

    # Returns whether the provider has deprecated the model, either by
    # announcing a `shutdown_date` or through its models.dev status. A
    # deprecated model usually keeps working until its shutdown date, but the
    # provider decides when it stops.
    def deprecated? : Bool
      metadata["status"]?.try(&.as_s?) == "deprecated" || !shutdown_date.nil?
    end

    # Returns the provider display name and model name combined, e.g.
    # "OpenAI - GPT-6.1 Sol".
    def label : String
      provider_name = provider_class.try(&.display_name) || provider
      "#{provider_name} - #{name}"
    end

    # :nodoc:
    def reasoning_option(type : String | Symbol) : Hash(String, JSON::Any)?
      reasoning_options.find { |option| option["type"]?.try(&.as_s?) == type.to_s }
    end

    # :nodoc:
    def reasoning_option_values(type : String | Symbol) : Array(String)
      Support::JSONValue.strings(reasoning_option(type).try(&.["values"]?))
    end

    # The standard text-token price columns, keyed by the kind `price` accepts.
    private PRICES = %w[input output cache_read cache_write]

    # Returns the standard text-token price for *kind* in USD per million
    # tokens, or nil if the registry has no such price. Valid kinds are
    # `:input`, `:output`, `:cache_read`, and `:cache_write`.
    #
    #     model.price(:input)  # => 2.5
    #     model.price(:output) # => 10.0
    def price(kind : String | Symbol) : Float64?
      text = pricing.text_tokens
      case kind.to_s
      when "input"       then text.input
      when "output"      then text.output
      when "cache_read"  then text.cache_read_input
      when "cache_write" then text.cache_write_input
      else
        raise ArgumentError.new("Unknown price kind: #{kind.inspect}. Valid kinds: #{PRICES.join(", ")}")
      end
    end

    # Builds a Cost for *tokens* using this model's pricing. *tokens* is a
    # Tokens object, anything responding to `tokens`, or a result that
    # carries its provider attempts, whose costs are then added up.
    #
    #     cost = model.cost_for(response.tokens)
    #     puts cost.total
    #
    # Pass `tier: :batch` to use the model's explicit batch rates.
    def cost_for(tokens, *, tier : String | Symbol = "standard") : Cost
      requests = usage_entries_of(tokens)
      unless requests.empty?
        complete = requests.all?(&.usage_available?)
        return Cost.aggregate(requests.map { |entry| cost_for(entry.tokens, tier: tier).as(Cost?) }, complete: complete)
      end

      usage = tokens.responds_to?(:tokens) ? tokens.tokens : tokens
      Cost.new(tokens: usage.as?(Tokens).try(&.without_reported_cost), model: self, tier: tier)
    end

    # Returns the Provider class registered for this model's provider slug, or
    # nil if no such provider is registered.
    def provider_class : Provider.class | Nil
      Provider.resolve(provider)
    end

    # Returns the model's primary function, inferred from its output
    # modalities: "chat", "embedding", "moderation", "image", "audio",
    # "video", "rerank", or "judgment".
    def type : String
      output = modalities.output
      return "embedding" if output.includes?("embeddings")
      return "moderation" if output.includes?("moderation")
      return "image" if output.includes?("image")
      return "audio" if output.includes?("audio")
      return "video" if output.includes?("video")
      return "rerank" if output.includes?("rerank")
      return "judgment" if output.includes?("judgment")

      "chat"
    end

    # The registry entry, as `new` reads it.
    #
    # :nodoc:
    def to_h : Hash(String, JSON::Any)
      data = {} of String => JSON::Any
      data["id"] = JSON::Any.new(id)
      data["name"] = JSON::Any.new(name)
      data["provider"] = JSON::Any.new(provider)
      data["family"] = JSON::Any.new(family)
      data["created_at"] = JSON::Any.new(Model.time_text(created_at))
      data["context_window"] = JSON::Any.new(context_window)
      data["max_output_tokens"] = JSON::Any.new(max_output_tokens)
      data["knowledge_cutoff"] = JSON::Any.new(Model.date_text(knowledge_cutoff))
      data["modalities"] = JSON::Any.new(modalities.to_h)
      data["capabilities"] = Support::JSONValue.from(capabilities)
      data["pricing"] = JSON::Any.new(registry_pricing.to_h)
      data["metadata"] = JSON::Any.new(metadata)
      # A JSON registry drops unlisted models, so the key stays out of it.
      data["unlisted_at"] = JSON::Any.new(Model.time_text(unlisted_at)) if unlisted_at
      data
    end

    # A Time as the registry writes it: "2025-01-31 00:00:00 UTC".
    protected def self.time_text(value : Time | String | Nil) : String?
      value.is_a?(Time) ? value.to_utc.to_s("%Y-%m-%d %H:%M:%S UTC") : value
    end

    # A date as the registry writes it: "2025-01-31".
    protected def self.date_text(value : Time | String | Nil) : String?
      value.is_a?(Time) ? value.to_s("%Y-%m-%d") : value
    end

    private def configured_prices(prices : Hash({String, String}, Hash(String, JSON::Any))) : Hash(String, JSON::Any)
      deployed = Support::JSONValue.string?(metadata["deployed_model_id"]?) ||
                 provider_class.try(&.deployed_model_id(id, CrystalLLM.config))
      result = {} of String => JSON::Any
      [deployed, id].compact.each do |model_id|
        prices_named(prices, model_id).each { |named| result = Support::Utils.deep_merge(result, named) }
      end
      result
    end

    private def prices_named(prices : Hash({String, String}, Hash(String, JSON::Any)),
                             model_id : String) : Array(Hash(String, JSON::Any))
      named = [] of Hash(String, JSON::Any)
      prices.each do |(slug, name), value|
        named << value if slug == provider && name != model_id && names?(name, model_id)
      end
      prices[{provider, model_id}]?.try { |value| named << value }
      named
    end

    private def names?(name : String, model_id : String) : Bool
      resolved = Models::Aliases.resolve(name, provider)
      resolved == model_id ||
        provider_class.try(&.resolve_registry_id(resolved, CrystalLLM.models, CrystalLLM.config)) == model_id
    end

    private def usage_entries_of(source) : Array(Accounting::Usage::Entry)
      if source.responds_to?(:usage_entries)
        source.usage_entries
      elsif source.responds_to?(:crystal_llm_usage_entries)
        source.crystal_llm_usage_entries
      else
        [] of Accounting::Usage::Entry
      end
    end

    private def pricing_data_with_long_context(pricing : Hash(String, JSON::Any)) : Hash(String, JSON::Any)
      pricing = Support::Utils.deep_dup(pricing)
      cost = metadata["cost"]?.try(&.as_h?)
      text = pricing["text_tokens"]?.try(&.as_h?) || {} of String => JSON::Any
      tiers = PricingCategory.context_tiers_from_cost(cost)
      if tiers.size > 1
        pairs = tiers.map { |(size, rates)| JSON::Any.new([JSON::Any.new(size), JSON::Any.new(rates)]) }
        text = text.merge({"context_tiers" => JSON::Any.new(pairs)})
        pricing["text_tokens"] = JSON::Any.new(text)
      end
      return pricing if Support::JSONValue.truthy?(text["long_context"]?)

      rates, threshold = PricingCategory.long_context_from_cost(cost)
      return pricing unless rates

      text = text.merge({"long_context" => JSON::Any.new(rates)})
      text["long_context_threshold"] = JSON::Any.new(threshold) if threshold
      pricing["text_tokens"] = JSON::Any.new(text)
      pricing
    end

    private def reasoning_options_from(data : Hash(String, JSON::Any)) : JSON::Any?
      Support::JSONValue.presence(data["reasoning_options"]?) ||
        Support::JSONValue.presence(metadata["reasoning_options"]?)
    end

    private def store_reasoning_options_metadata : Nil
      return if reasoning_options.empty?

      metadata["reasoning_options"] = JSON::Any.new(reasoning_options.map { |option| JSON::Any.new(option) })
    end

    private def normalize_reasoning_options(options : JSON::Any?) : Array(Hash(String, JSON::Any))
      entries = options.try(&.as_a?) || [] of JSON::Any
      entries.compact_map do |option|
        hash = option.as_h?
        next unless hash

        normalized = hash.dup
        if type = Support::JSONValue.string?(normalized["type"]?)
          normalized["type"] = JSON::Any.new(type)
        end
        if normalized.has_key?("values")
          normalized["values"] = Support::JSONValue.from(Support::JSONValue.strings(normalized["values"]))
        end
        normalized
      end
    end

    # :nodoc:
    def inspect_attributes
      {id: id, provider: provider, name: name}
    end
  end

  # A subclass nothing uses, for the reason `SubclassedChat` in chat.cr gives:
  # an application's (or a spec's) subclass is then never the first.
  private class SubclassedModel < Model
  end
end
