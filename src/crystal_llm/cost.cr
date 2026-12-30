# ported from lib/ruby_llm/cost.rb @ ruby_llm 2.3.0
require "json"

module CrystalLLM
  # A Cost prices token usage in US dollars using pricing from the model
  # registry. Usage entries own accounting events; Message and Chat aggregate
  # calls, and `Model#cost_for` prices any token usage against a specific
  # model.
  #
  #     response = chat.ask "Summarize Crystal's type system."
  #     response.cost.total
  #
  #     cost = model.cost_for(response.tokens)
  #     cost.input
  #     cost.output
  #
  # The components are CrystalLLM's normalized token buckets: `input`,
  # `output`, `cache_read`, `cache_write`, and `thinking`, plus the units some
  # operations are billed in: `characters`, `audio_seconds`, and
  # `search_units`. When the registry lacks pricing for usage that occurred,
  # the affected component and `total` return nil instead of a false zero.
  #
  # When the provider reports the exact cost of a call, `total` returns the
  # reported amount instead of a registry-price estimate, even when registry
  # pricing is missing.
  #
  # Costs are computed when the object is built. Readers do not recalculate
  # them when registry prices change. `aggregate` and `from_h` return the same
  # class, so a single call, a whole chat, and a stored breakdown all read the
  # same way.
  #
  # Divergences from ruby_llm:
  # - `COMPONENTS` is the `Component` enum; `category` and `tier` are Strings
  #   (Symbols are accepted) rather than symbols.
  # - `to_h` returns a String-keyed `Hash(String, JSON::Any)`.
  # - `model` is a Model or a model id; ruby_llm's `to_llm` branch serves
  #   database records, which live outside this shard.
  class Cost
    include Support::Inspectable

    # :nodoc:
    enum Component
      Input
      Output
      CacheRead
      CacheWrite
      Thinking
      Characters
      AudioSeconds
      SearchUnits

      # The name ruby_llm gives the component, e.g. "cache_read".
      def key : String
        to_s.underscore
      end

      # Whether the component counts units other than tokens.
      def unit? : Bool
        characters? || audio_seconds? || search_units?
      end
    end

    # :nodoc:
    PER_MILLION = 1_000_000.0

    alias Amounts = Hash(Component, Float64?)

    # Combines several costs into one Cost that sums each component. Ignores
    # nil entries. A component returns nil when pricing was missing for one
    # of the calls, or when no call has a cost for that component. Pass
    # `complete: false` when some requests are still running or their costs
    # are unknown; `total` then remains nil.
    #
    #     cost = CrystalLLM::Cost.aggregate(messages.map(&.cost))
    #     cost.total
    def self.aggregate(costs : Enumerable(Cost?), *, complete : Bool = true) : Cost
      costs = costs.to_a.compact.select(&.tokens?)

      missing = Component.values.select do |component|
        costs.any?(&.missing?(component))
      end

      amounts = Amounts.new
      Component.each do |component|
        values = costs.compact_map(&.amount(component))
        amounts[component] = missing.includes?(component) || values.empty? ? nil : values.sum
      end

      new(amounts: amounts, missing: missing, reported: !costs.empty?, complete: complete,
        total: aggregate_total(costs))
    end

    # Rebuilds a cost from a stored breakdown Hash, as produced by `to_h` and
    # persisted alongside a usage entry. The component readers return the
    # recorded amounts and `total` equals the recorded "total".
    #
    #     CrystalLLM::Cost.from_h({"input" => 0.0001, "total" => 0.0003}).total
    def self.from_h(hash : Hash(String, JSON::Any), *, tokens : Tokens? = nil) : Cost
      amounts = Amounts.new
      Component.each { |component| amounts[component] = recorded_amount(hash, component.key) }
      total_recorded = hash.has_key?("total")
      total = total_recorded ? recorded_amount(hash, "total") : nil
      missing = missing_recorded_components(amounts, tokens, total)

      new(amounts: amounts, missing: missing, reported: recorded_tokens?(amounts, tokens, total_recorded),
        total: total)
    end

    # Accepts any String-keyed Hash of numbers, or a NamedTuple such as
    # `{input: 0.0001, total: 0.0003}`.
    def self.from_h(hash, *, tokens : Tokens? = nil) : Cost
      data = {} of String => JSON::Any
      hash.each do |key, value|
        data[key.to_s] = value.is_a?(Int) ? JSON::Any.new(value.to_i64) : Support::JSONValue.from(value)
      end
      from_h(data, tokens: tokens)
    end

    private def self.recorded_amount(hash : Hash(String, JSON::Any), key : String) : Float64?
      case raw = hash[key]?.try(&.raw)
      when String  then raw.to_f64
      when Int64   then raw.to_f64
      when Float64 then raw
      end
    end

    private def self.aggregate_total(costs : Array(Cost)) : Float64?
      totals = costs.map(&.total)
      return nil if totals.empty? || totals.any?(Nil)

      totals.compact.sum
    end

    private def self.missing_recorded_components(amounts : Amounts, tokens : Tokens?,
                                                 total : Float64?) : Array(Component)
      if tokens
        Component.values.reject(&.thinking?).select do |component|
          (token_count(tokens, component) || 0.0) > 0 && amounts[component].nil?
        end
      elsif total && amounts.values.any? { |amount| !amount.nil? }
        [] of Component
      else
        Component.values.select { |component| amounts[component].nil? }
      end
    end

    private def self.recorded_tokens?(amounts : Amounts, tokens : Tokens?, total_recorded : Bool) : Bool
      return true if total_recorded
      return Component.values.any? { |component| !token_count(tokens, component).nil? } if tokens

      amounts.values.any? { |amount| !amount.nil? }
    end

    # The count *tokens* holds for *component*, as ruby_llm's
    # `tokens.public_send(component)`.
    protected def self.token_count(tokens : Tokens, component : Component) : Float64?
      count = case component
              in .input?         then tokens.input
              in .output?        then tokens.output
              in .cache_read?    then tokens.cache_read
              in .cache_write?   then tokens.cache_write
              in .thinking?      then tokens.thinking
              in .characters?    then tokens.characters
              in .audio_seconds? then tokens.audio_seconds
              in .search_units?  then tokens.search_units
              end
      count.try(&.to_f64)
    end

    @amounts : Amounts
    @missing : Array(Component)
    @reported : Bool
    @complete : Bool
    @total : Float64?
    @tokens : Tokens? = nil
    @model : Model? = nil
    @category : String = "text_tokens"
    @input_details : Hash(String, Int64?)? = nil
    @output_details : Hash(String, Int64?)? = nil
    @tier : String = "standard"
    @cache_write_multipliers : Hash(String, Float64)? = nil

    # Prices *tokens* against *model*. *category* names the pricing category
    # the operation bills under, *tier* is "standard" or "batch", and
    # *input_details* and *output_details* split image-generation tokens into
    # "text_tokens" and "image_tokens".
    #
    # :nodoc:
    def initialize(*, tokens : Tokens? = nil, model : Model | String | Nil = nil,
                   category : String | Symbol = "text_tokens", input_details = nil, output_details = nil,
                   tier : String | Symbol = "standard", complete : Bool = true, total : Number? = nil)
      @amounts = Amounts.new
      @missing = [] of Component
      @reported = false
      @tokens = tokens
      @model = normalize_model(model)
      @category = category.to_s
      @input_details = Cost.normalize_details(input_details)
      @output_details = Cost.normalize_details(output_details)
      @tier = tier.to_s
      Component.each { |component| @amounts[component] = amount_for(component) }
      @missing = Component.values.select { |component| missing_component?(component) }
      @reported = Component.values.any? { |component| !tokens_for(component).nil? }
      total = total.try(&.to_f64)
      total = reported_total if total.nil?
      @reported ||= !total.nil?
      @complete = complete
      @total = total
    end

    # Builds a cost from recorded amounts.
    #
    # :nodoc:
    def initialize(*, amounts : Amounts, missing : Array(Component)? = nil, reported : Bool = false,
                   complete : Bool = true, total : Number? = nil)
      @amounts = amounts
      @missing = missing || [] of Component
      @reported = reported
      @complete = complete
      @total = total.try(&.to_f64)
    end

    # Returns the cost of input tokens in US dollars, or nil when the token
    # count or its pricing is unavailable.
    def input : Float64?
      amount(Component::Input)
    end

    # Returns the cost of billable output tokens in US dollars, or nil when
    # the token count or its pricing is unavailable.
    def output : Float64?
      amount(Component::Output)
    end

    # Returns the cost of cache-read input tokens in US dollars, or nil.
    def cache_read : Float64?
      amount(Component::CacheRead)
    end

    # Returns the cost of cache-write input tokens in US dollars, or nil.
    def cache_write : Float64?
      amount(Component::CacheWrite)
    end

    # Returns the cost of thinking tokens in US dollars, or nil when the
    # model does not price reasoning output separately from regular output or
    # the token count is unavailable. When not priced separately, thinking
    # tokens are part of `output`.
    def thinking : Float64?
      amount(Component::Thinking)
    end

    # Returns the cost of billed characters in US dollars, or nil.
    def characters : Float64?
      amount(Component::Characters)
    end

    # Returns the cost of billed seconds of audio in US dollars, or nil.
    def audio_seconds : Float64?
      amount(Component::AudioSeconds)
    end

    # Returns the cost of billed search units in US dollars, or nil.
    def search_units : Float64?
      amount(Component::SearchUnits)
    end

    # Returns the sum of all components in US dollars, or the exact amount
    # the provider reported when it reported one. Returns nil when there is
    # no usage, or when pricing is missing for usage that occurred and the
    # provider reported no cost.
    def total : Float64?
      return nil unless @complete
      return nil unless tokens?
      return @total unless @total.nil?
      return nil unless @missing.empty?

      amounts = @amounts.values.compact
      return nil if amounts.empty?

      amounts.sum
    end

    # Returns a hash of component costs in US dollars, plus "total", omitting
    # nil values.
    def to_h : Hash(String, JSON::Any)
      hash = {} of String => JSON::Any
      Component.each do |component|
        amount(component).try { |value| hash[component.key] = JSON::Any.new(value) }
      end
      total.try { |value| hash["total"] = JSON::Any.new(value) }
      hash
    end

    # Whether any usage was reported.
    #
    # :nodoc:
    def tokens? : Bool
      @reported
    end

    # :nodoc:
    def missing?(component : Component) : Bool
      @missing.includes?(component)
    end

    # The amount recorded for *component*.
    #
    # :nodoc:
    def amount(component : Component) : Float64?
      @amounts[component]?
    end

    # Whether the text and image halves of image tokens were priced apart.
    #
    # :nodoc:
    def detailed_tokens? : Bool
      detailed_image_input? || detailed_image_output?
    end

    private def reported_total : Float64?
      @tokens.try(&.reported_cost)
    end

    private def missing_component?(component : Component) : Bool
      return image_tokens_missing?(image_input_parts) if component.input? && detailed_image_input?
      return image_tokens_missing?(image_output_parts) if component.output? && detailed_image_output?
      return cache_write_missing? if component.cache_write? && repriced_cache_writes?

      (tokens_for(component) || 0.0) > 0 && price_for(component).nil?
    end

    private def amount_for(component : Component) : Float64?
      return image_token_amount(image_input_parts) if component.input? && detailed_image_input?
      return image_token_amount(image_output_parts) if component.output? && detailed_image_output?
      return cache_write_amount if component.cache_write? && repriced_cache_writes?

      token_count = tokens_for(component)
      return nil if token_count.nil?
      return 0.0 if token_count.zero?

      price = price_for(component)
      return nil unless price

      token_count * price / PER_MILLION
    end

    private def tokens_for(component : Component) : Float64?
      tokens = @tokens
      return nil unless tokens
      return nil if component.thinking? && !thinking_priced_separately?

      Cost.token_count(tokens, component)
    end

    private def price_for(component : Component) : Float64?
      case component
      in .input?       then input_price
      in .output?      then output_price
      in .cache_read?  then text_price("cache_read_input_per_million", text_pricing.cache_read_input)
      in .cache_write? then text_price("cache_write_input_per_million", text_pricing.cache_write_input)
      in .thinking?    then text_price("reasoning_output_per_million", text_pricing.reasoning_output)
      in .characters?, .audio_seconds?, .search_units?
        unit_price(component)
      end
    end

    private def unit_price(unit : Component) : Float64?
      pricing = @model.try(&.pricing)
      return nil unless pricing

      category = pricing.category?(unit.key)
      return nil unless category

      @tier == "batch" ? category.batch.try(&.input_per_million) : category.input
    end

    private def input_price : Float64?
      return text_input_price if @category == "text_tokens" || image_cost?

      category_pricing.input || text_input_price
    end

    private def output_price : Float64?
      return text_output_price if @category == "text_tokens"

      category_pricing.output || text_output_price
    end

    private def text_input_price : Float64?
      text_price("input_per_million", text_pricing.input)
    end

    private def text_output_price : Float64?
      text_price("output_per_million", text_pricing.output)
    end

    private def text_price(attribute : String, standard_price : Float64?) : Float64?
      return text_pricing.batch.try(&.price(attribute)) if @tier == "batch"

      text_pricing.tier_for(prompt_tokens).try(&.price(attribute)) || standard_price
    end

    private def prompt_tokens : Int64
      tokens = @tokens
      return 0_i64 unless tokens

      (tokens.input || 0_i64) + (tokens.cache_read || 0_i64) + (tokens.cache_write || 0_i64)
    end

    private def text_pricing : Model::PricingCategory
      @model.try(&.pricing.text_tokens) || Model::PricingCategory.new
    end

    private def image_pricing : Model::PricingCategory
      @model.try(&.pricing.images) || Model::PricingCategory.new
    end

    private def category_pricing : Model::PricingCategory
      return image_pricing if image_cost?

      @model.try(&.pricing.category?(@category)) || Model::PricingCategory.new
    end

    private def repriced_cache_writes? : Bool
      !cache_write_multipliers.empty?
    end

    private def cache_write_amount : Float64?
      return nil if cache_write_missing?

      cache_write_parts.sum(0.0) { |(count, price)| count * (price || 0.0) / PER_MILLION }
    end

    private def cache_write_missing? : Bool
      cache_write_parts.any? { |(_, price)| price.nil? } # ameba:disable Style/IsAFilter
    end

    # Each cache lifetime the provider prices differently, then whatever is
    # left at the standard cache-write price.
    private def cache_write_parts : Array({Float64, Float64?})
      by_ttl = cache_write_by_ttl
      base = input_price
      parts = cache_write_multipliers.map do |ttl, multiplier|
        {by_ttl[ttl].to_f64, base.try { |price| price * multiplier }}
      end
      standard = (@tokens.try(&.cache_write) || 0_i64).to_f64 - parts.sum(0.0, &.first)
      parts << {standard, price_for(Component::CacheWrite)} if standard > 0
      parts
    end

    private def cache_write_multipliers : Hash(String, Float64)
      @cache_write_multipliers ||= begin
        multipliers = {} of String => Float64
        if model = @model
          provider = model.provider_class
          cache_write_by_ttl.each_key do |ttl|
            multiplier = provider.try(&.cache_write_input_multiplier(model.id, ttl))
            multipliers[ttl] = multiplier.to_f64 if multiplier
          end
        end
        multipliers
      end
    end

    private def cache_write_by_ttl : Hash(String, Tokens::Count)
      @tokens.try(&.cache_write_by_ttl) || {} of String => Tokens::Count
    end

    private def image_cost? : Bool
      @category == "image" || @category == "images"
    end

    private def detailed_image_input? : Bool
      detailed_image_tokens?(@input_details, image_input_parts)
    end

    private def detailed_image_output? : Bool
      detailed_image_tokens?(@output_details, image_output_parts)
    end

    private def detailed_image_tokens?(details : Hash(String, Int64?)?, parts : Array({Int64?, Float64?})) : Bool
      image_cost? && !details.nil? && parts.any? { |(tokens, _)| !tokens.nil? }
    end

    private def image_token_amount(parts : Array({Int64?, Float64?})) : Float64?
      return nil if image_tokens_missing?(parts)

      parts.sum(0.0) do |(token_count, price)|
        next 0.0 if token_count.nil? || token_count.zero? || price.nil?

        token_count * price / PER_MILLION
      end
    end

    private def image_tokens_missing?(parts : Array({Int64?, Float64?})) : Bool
      parts.any? do |(token_count, price)|
        (token_count || 0_i64) > 0 && price.nil?
      end
    end

    # The text and image halves of image-generation input, as
    # `{token count, price}`.
    private def image_input_parts : Array({Int64?, Float64?})
      [
        {@input_details.try(&.["text_tokens"]?), text_input_price},
        {@input_details.try(&.["image_tokens"]?), image_pricing.input || text_input_price},
      ]
    end

    # The text and image halves of image-generation output, as
    # `{token count, price}`.
    private def image_output_parts : Array({Int64?, Float64?})
      [
        {@output_details.try(&.["text_tokens"]?), text_output_price},
        {@output_details.try(&.["image_tokens"]?), image_pricing.output || text_output_price},
      ]
    end

    private def thinking_priced_separately? : Bool
      reasoning_price = price_for(Component::Thinking)
      return false unless reasoning_price

      output_price = output_price_beside_thinking
      output_price.nil? || reasoning_price != output_price
    end

    # A context tier without a thinking price leaves the standard one, which
    # compares with the output price listed beside it.
    private def output_price_beside_thinking : Float64?
      if @tier == "batch" || text_pricing.tier_for(prompt_tokens).try(&.price("reasoning_output_per_million"))
        return text_output_price
      end

      text_pricing.output
    end

    private def normalize_model(model : Model | String | Nil) : Model?
      case model
      in String then CrystalLLM.models.find(model)
      in Model  then model
      in Nil    then nil
      end
    rescue ModelNotFoundError
      nil
    end

    # :nodoc:
    def self.normalize_details(details) : Hash(String, Int64?)?
      return nil if details.nil?

      normalized = {} of String => Int64?
      details.each do |key, value|
        normalized[key.to_s] = case value
                               when Int       then value.to_i64
                               when Float     then value.to_i64
                               when JSON::Any then Support::JSONValue.integer?(value)
                               end
      end
      normalized
    end

    # :nodoc:
    def inspect_attributes
      to_h
    end
  end
end
