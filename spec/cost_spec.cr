# ported from spec/ruby_llm/cost_spec.rb @ ruby_llm 2.3.0.

require "./spec_helper"

private EPSILON = 0.0000000001

private def priced(pricing : String, id = "priced-model", provider = "openai") : CrystalLLM::Model
  model_from(%({"id": "#{id}", "name": "Model", "provider": "#{provider}", "pricing": #{pricing}}))
end

private def standard_model : CrystalLLM::Model
  priced(%({"text_tokens": {"standard": {"input_per_million": 1.0, "output_per_million": 2.0,
    "cache_read_input_per_million": 0.25, "cache_write_input_per_million": 1.25}}}))
end

private def long_context_model : CrystalLLM::Model
  priced(%({"text_tokens": {
    "standard": {"input_per_million": 5.0, "output_per_million": 30.0, "cache_read_input_per_million": 0.5},
    "long_context": {"input_per_million": 10.0, "output_per_million": 45.0, "cache_read_input_per_million": 1.0},
    "long_context_threshold": 272000}}))
end

private def tokens(**counts) : CrystalLLM::Tokens
  CrystalLLM::Tokens.new(**counts)
end

private def cost(tokens : CrystalLLM::Tokens?, model, **options) : CrystalLLM::Cost
  CrystalLLM::Cost.new(**options, tokens: tokens, model: model)
end

# Prices one-hour cache writes at twice the input price, as Anthropic does.
private class SpecAnthropic < CrystalLLM::Provider
  def self.cache_write_input_multiplier(model_id : String, ttl : String) : Float64?
    ttl == "1h" ? 2.0 : nil
  end
end

private alias Component = CrystalLLM::Cost::Component

describe CrystalLLM::Cost do
  describe "#total" do
    it "calculates input, output, cache read, and cache write costs from normalized token buckets" do
      cost = cost(tokens(input: 1_000, output: 2_000, cache_read: 300, cache_write: 100), standard_model)

      cost.input.not_nil!.should be_close(0.001, EPSILON)
      cost.output.not_nil!.should be_close(0.004, EPSILON)
      cost.cache_read.not_nil!.should be_close(0.000075, EPSILON)
      cost.cache_write.not_nil!.should be_close(0.000125, EPSILON)
      cost.total.not_nil!.should be_close(0.0052, EPSILON)
    end

    it "trusts input tokens as the standard input bucket" do
      cost = cost(tokens(input: 700, cache_read: 300), standard_model)

      cost.input.not_nil!.should be_close(0.0007, EPSILON)
      cost.cache_read.not_nil!.should be_close(0.000075, EPSILON)
      cost.total.not_nil!.should be_close(0.000775, EPSILON)
    end

    it "calculates image costs from text and image input details" do
      image_model = priced(%({"text_tokens": {"standard": {"input_per_million": 5.0}},
        "images": {"standard": {"input_per_million": 10.0, "output_per_million": 40.0}}}))
      cost = cost(tokens(input: 350, output: 50), image_model, category: :images,
        input_details: {"text_tokens" => 100, "image_tokens" => 250})

      cost.input.not_nil!.should be_close(0.003, EPSILON)
      cost.output.not_nil!.should be_close(0.002, EPSILON)
      cost.total.not_nil!.should be_close(0.005, EPSILON)
    end

    it "does not price thinking tokens separately when output already includes them" do
      cost = cost(tokens(input: 50, output: 1306, thinking: 1087), standard_model)

      cost.output.not_nil!.should be_close(0.002612, EPSILON)
      cost.thinking.should be_nil
      cost.total.not_nil!.should be_close(0.002662, EPSILON)
    end

    it "prices thinking tokens separately when the model has distinct reasoning pricing" do
      reasoning_model = priced(%({"text_tokens": {"standard": {"input_per_million": 2.0,
        "output_per_million": 8.0, "reasoning_output_per_million": 3.0}}}), provider: "perplexity")
      cost = cost(tokens(input: 33, output: 11_395, thinking: 193_947), reasoning_model)

      cost.input.not_nil!.should be_close(0.000066, EPSILON)
      cost.output.not_nil!.should be_close(0.09116, EPSILON)
      cost.thinking.not_nil!.should be_close(0.581841, EPSILON)
      cost.total.not_nil!.should be_close(0.673067, EPSILON)
    end

    it "does not double-count thinking tokens when reasoning pricing matches output pricing" do
      inclusive_model = priced(%({"text_tokens": {"standard": {"output_per_million": 12.0,
        "reasoning_output_per_million": 12.0}}}), provider: "openrouter")
      cost = cost(tokens(output: 1_000, thinking: 800), inclusive_model)

      cost.output.should eq(0.012)
      cost.thinking.should be_nil
      cost.total.should eq(0.012)
    end

    it "uses long-context rates when the prompt exceeds the model threshold" do
      short = cost(tokens(input: 100_000, output: 10_000), long_context_model)
      long = cost(tokens(input: 500_000, output: 10_000), long_context_model)

      short.total.not_nil!.should be_close(0.8, EPSILON)
      long.total.not_nil!.should be_close(5.45, EPSILON)
    end

    it "keeps thinking inside output above the threshold, unless it is priced separately there" do
      costs = ["", %(, "reasoning_output_per_million": 20)].map do |thinking|
        cost(tokens(input: 300_000, output: 10_000, thinking: 6_000), priced(%({"text_tokens": {
          "standard": {"input_per_million": 1, "output_per_million": 10, "reasoning_output_per_million": 10},
          "long_context": {"input_per_million": 2, "output_per_million": 15#{thinking}},
          "long_context_threshold": 200000}}), id: "google/gemini-2.5-pro", provider: "openrouter"))
      end

      costs.first.thinking.should be_nil
      costs.last.thinking.not_nil!.should be_close(0.12, 1e-9)
      costs.first.total.not_nil!.should be_close(0.75, 1e-9)
    end

    it "keeps batch thinking inside output, unless it is priced separately in the batch tier" do
      costs = [5, 10].map do |thinking|
        cost(tokens(input: 300_000, output: 10_000, thinking: 6_000), priced(%({"text_tokens": {
          "standard": {"input_per_million": 1, "output_per_million": 10, "reasoning_output_per_million": 10},
          "long_context": {"input_per_million": 2, "output_per_million": 15},
          "long_context_threshold": 200000,
          "batch": {"input_per_million": 0.5, "output_per_million": 5, "reasoning_output_per_million": #{thinking}}
          }}), id: "google/gemini-2.5-pro", provider: "openrouter"), tier: :batch)
      end

      costs.first.thinking.should be_nil
      costs.last.thinking.not_nil!.should be_close(0.06, 1e-9)
      costs.first.total.not_nil!.should be_close(0.2, 1e-9)
    end

    it "counts cache tokens toward the long-context prompt threshold" do
      cost = cost(tokens(input: 100_000, output: 1_000, cache_read: 200_000), long_context_model)

      cost.input.not_nil!.should be_close(1.0, EPSILON)
      cost.cache_read.not_nil!.should be_close(0.2, EPSILON)
      cost.output.not_nil!.should be_close(0.045, EPSILON)
    end

    it "returns nil when pricing is missing for tokens that were used" do
      incomplete = priced(%({"text_tokens": {"standard": {"input_per_million": 1.0}}}))
      cost = cost(tokens(input: 10, output: 5), incomplete)

      cost.input.should eq(0.00001)
      cost.output.should be_nil
      cost.total.should be_nil
    end

    it "does not require pricing for token buckets that were not used" do
      input_only = priced(%({"text_tokens": {"standard": {"input_per_million": 1.0}}}))
      cost = cost(tokens(input: 10), input_only)

      cost.output.should be_nil
      cost.total.should eq(0.00001)
    end

    it "returns nil when there is no token usage" do
      CrystalLLM::Cost.new(model: standard_model).total.should be_nil
    end
  end

  describe "cache writes by lifetime" do
    it "prices one-hour cache writes at the provider's multiple of the input price" do
      CrystalLLM::Provider.register(:anthropic, SpecAnthropic)
      claude = priced(%({"text_tokens": {"standard": {"input_per_million": 3.0,
        "cache_write_input_per_million": 3.75}}}), provider: "anthropic")

      one_hour = cost(tokens(input: 0, cache_write: 100_000, cache_write_by_ttl: {"1h" => 100_000}), claude)
      one_hour.cache_write.not_nil!.should be_close(0.6, 0.0000001)

      mixed = cost(tokens(input: 0, cache_write: 3_000, cache_write_by_ttl: {"5m" => 1_000, "1h" => 2_000}), claude)
      expected = ((1_000 * 3.75) + (2_000 * 3.0 * 2)) / 1_000_000.0
      mixed.cache_write.not_nil!.should be_close(expected, 0.0000001)
      mixed.total.not_nil!.should be_close(expected, 0.0000001)
    end

    it "keeps the registry cache-write price for lifetimes the provider does not price separately" do
      cost = cost(tokens(cache_write: 100, cache_write_by_ttl: {"1h" => 100}), standard_model)
      cost.cache_write.not_nil!.should be_close(0.000125, EPSILON)
    end

    it "prices one-hour writes from the input price when the registry has no cache-write price" do
      CrystalLLM::Provider.register(:anthropic, SpecAnthropic)
      input_only = priced(%({"text_tokens": {"standard": {"input_per_million": 3.0}}}), provider: "anthropic")
      cost = cost(tokens(cache_write: 100, cache_write_by_ttl: {"1h" => 100}), input_only)

      cost.cache_write.not_nil!.should be_close(0.0006, EPSILON)
      cost.total.not_nil!.should be_close(0.0006, EPSILON)
    end

    it "leaves the cache-write cost unknown when the input price is missing" do
      CrystalLLM::Provider.register(:anthropic, SpecAnthropic)
      unpriced = priced(%({"text_tokens": {"standard": {"cache_write_input_per_million": 3.75}}}),
        provider: "anthropic")
      cost = cost(tokens(cache_write: 100, cache_write_by_ttl: {"1h" => 100}), unpriced)

      cost.cache_write.should be_nil
      cost.total.should be_nil
    end
  end

  describe "provider-reported cost" do
    it "prefers the reported cost over the registry estimate" do
      cost = cost(tokens(input: 1_000, output: 2_000, reported_cost: 0.0042), standard_model)

      cost.input.not_nil!.should be_close(0.001, EPSILON)
      cost.total.should eq(0.0042)
    end

    it "returns the reported cost when registry pricing is missing" do
      cost = cost(tokens(input: 10, output: 5, reported_cost: 0.0042), nil)

      cost.input.should be_nil
      cost.total.should eq(0.0042)
    end

    it "reports usage even when the provider returned only a cost" do
      cost = cost(tokens(reported_cost: 0.0042), nil)

      cost.tokens?.should be_true
      cost.total.should eq(0.0042)
    end

    it "estimates from the registry when no cost was reported" do
      cost(tokens(input: 1_000, output: 2_000), standard_model).total.not_nil!.should be_close(0.005, EPSILON)
    end

    it "sums reported costs across aggregated attempts" do
      first = cost(tokens(input: 10, reported_cost: 0.001), nil)
      second = cost(tokens(input: 20, reported_cost: 0.002), nil)

      CrystalLLM::Cost.aggregate([first, second]).total.not_nil!.should be_close(0.003, EPSILON)
    end

    it "mixes reported and estimated totals in an aggregate" do
      reported = cost(tokens(input: 10, reported_cost: 0.001), nil)
      estimated = cost(tokens(input: 1_000, output: 2_000), standard_model)

      CrystalLLM::Cost.aggregate([reported, estimated]).total.not_nil!.should be_close(0.006, EPSILON)
    end

    it "round-trips the reported total through to_h" do
      restored = CrystalLLM::Cost.from_h(cost(tokens(input: 10, output: 5, reported_cost: 0.0042), nil).to_h)
      restored.total.should eq(0.0042)
    end
  end

  describe ".aggregate" do
    it "sums costs while preserving nil for missing pricing" do
      priced = cost(tokens(input: 10), standard_model)
      missing = cost(tokens(output: 10), nil)
      aggregate = CrystalLLM::Cost.aggregate([priced, missing])

      aggregate.input.should eq(0.00001)
      aggregate.output.should be_nil
      aggregate.total.should be_nil
    end

    it "ignores entries without token usage" do
      priced = cost(tokens(input: 10), standard_model)
      empty = CrystalLLM::Cost.new(model: standard_model)

      CrystalLLM::Cost.aggregate([nil, empty, priced]).total.should eq(0.00001)
      CrystalLLM::Cost.aggregate([empty]).tokens?.should be_false
    end

    it "leaves a component unknown when one call could not price it" do
      priced = cost(tokens(input: 10), standard_model)
      unpriced = cost(tokens(input: 10), nil)

      CrystalLLM::Cost.aggregate([priced, unpriced]).input.should be_nil
    end
  end

  describe ".from_h" do
    it "reads component amounts and total from a stored breakdown" do
      cost = CrystalLLM::Cost.from_h({"input" => 0.001, "output" => 0.004, "total" => 0.005})

      cost.input.should eq(0.001)
      cost.output.should eq(0.004)
      cost.cache_read.should be_nil
      cost.total.should eq(0.005)
    end

    it "accepts a NamedTuple" do
      CrystalLLM::Cost.from_h({input: 0.001, output: 0.004, total: 0.005}).total.should eq(0.005)
    end

    it "reads numeric strings, as JSON encodes decimal amounts" do
      cost = CrystalLLM::Cost.from_h({"input" => "0.001", "output" => "0.004", "total" => "0.123"})

      cost.input.should eq(0.001)
      cost.total.should eq(0.123)
    end

    it "preserves a recorded total when component costs were not stored" do
      CrystalLLM::Cost.from_h({total: 0.005}).total.should eq(0.005)
    end

    it "preserves a recorded total when token counts were not stored" do
      CrystalLLM::Cost.from_h({total: 0.005}, tokens: tokens).total.should eq(0.005)
    end

    it "keeps missing historical pricing missing when token usage is known" do
      cost = CrystalLLM::Cost.from_h({} of String => JSON::Any, tokens: tokens(input: 10))
      priced = cost(tokens(input: 10), standard_model)

      cost.input.should be_nil
      cost.total.should be_nil
      cost.missing?(Component::Input).should be_true
      CrystalLLM::Cost.aggregate([cost, priced]).input.should be_nil
    end

    it "totals a stored breakdown that recorded every component with tokens" do
      CrystalLLM::Cost.from_h({input: 0.001}, tokens: tokens(input: 10, output: 0)).total.should eq(0.001)
    end

    it "reports no total for a stored breakdown whose token counts are unknown" do
      CrystalLLM::Cost.from_h({input: 0.001}, tokens: tokens).total.should be_nil
      CrystalLLM::Cost.from_h({} of String => JSON::Any, tokens: tokens(input: 0)).total.should be_nil
    end

    it "aggregates a restored reported cost the way it aggregated the live one" do
      usage = tokens(input: 10, output: 5, reported_cost: 0.0042)
      live = cost(usage, nil)
      restored = CrystalLLM::Cost.from_h(live.to_h, tokens: usage)
      priced = cost(tokens(input: 1_000), standard_model)
      aggregate = CrystalLLM::Cost.aggregate([restored, priced])

      aggregate.input.should be_nil
      aggregate.total.not_nil!.should be_close(0.0052, EPSILON)
      aggregate.to_h.should eq(CrystalLLM::Cost.aggregate([live, priced]).to_h)
    end

    it "keeps thinking billed inside output priced after a round trip with tokens" do
      reasoning_model = priced(%({"text_tokens": {"standard": {"input_per_million": 2.0,
        "output_per_million": 8.0, "reasoning_output_per_million": 3.0}}}), provider: "perplexity")
      usage = tokens(input: 50, output: 1306, thinking: 1087)
      live = [cost(usage, standard_model), cost(usage, reasoning_model)]
      restored = live.map { |live_cost| CrystalLLM::Cost.from_h(live_cost.to_h, tokens: usage) }

      restored.first.missing?(:thinking).should be_false
      CrystalLLM::Cost.from_h(live.first.to_h.reject("total"), tokens: usage).total.not_nil!
        .should be_close(live.first.total.not_nil!, EPSILON)
      CrystalLLM::Cost.aggregate(restored).to_h.should eq(CrystalLLM::Cost.aggregate(live).to_h)
      CrystalLLM::Cost.aggregate(restored).thinking.not_nil!.should be_close(0.003261, EPSILON)
    end

    it "round-trips a live cost through to_h" do
      live = cost(tokens(input: 1_000, output: 2_000), standard_model)
      restored = CrystalLLM::Cost.from_h(live.to_h)

      restored.to_h.should eq(live.to_h)
      restored.total.should eq(live.total)
    end

    it "returns a nil total when the stored breakdown recorded no total" do
      cost = CrystalLLM::Cost.from_h({"input" => 0.001})

      cost.input.should eq(0.001)
      cost.total.should be_nil
    end

    it "aggregates several stored costs" do
      a = CrystalLLM::Cost.from_h({"input" => 0.001, "output" => 0.004, "total" => 0.005})
      b = CrystalLLM::Cost.from_h({"input" => 0.0005, "output" => 0.002, "total" => 0.0025})
      aggregate = CrystalLLM::Cost.aggregate([a, b])

      aggregate.input.not_nil!.should be_close(0.0015, EPSILON)
      aggregate.output.not_nil!.should be_close(0.006, EPSILON)
      aggregate.total.not_nil!.should be_close(0.0075, EPSILON)
    end

    it "aggregates stored costs that recorded different components the way it aggregated the live ones" do
      live = [tokens(input: 1_000, output: 1_000), tokens(input: 1_000, output: 1_000, cache_read: 1_000)]
        .map { |usage| cost(usage, standard_model) }
      stored = live.map { |entry| CrystalLLM::Cost.from_h(entry.to_h) }

      CrystalLLM::Cost.aggregate(stored).cache_read.should eq(live.last.cache_read)
      CrystalLLM::Cost.aggregate(stored).to_h.should eq(CrystalLLM::Cost.aggregate(live).to_h)
    end

    it "keeps the components of a stored total without a breakdown unknown" do
      stored = CrystalLLM::Cost.from_h({total: 0.005})
      live = cost(tokens(input: 1_000), standard_model)

      CrystalLLM::Cost.aggregate([stored, live]).input.should be_nil
    end

    it "aggregates a stored cost mixed with a live cost" do
      stored = CrystalLLM::Cost.from_h({"input" => 0.001, "output" => 0.004, "total" => 0.005})
      live = cost(tokens(input: 1_000), standard_model)
      aggregate = CrystalLLM::Cost.aggregate([stored, live])

      aggregate.input.not_nil!.should be_close(0.002, EPSILON)
      aggregate.output.should eq(0.004)
      aggregate.total.not_nil!.should be_close(0.006, EPSILON)
    end

    it "reports nothing when the stored breakdown is empty" do
      cost = CrystalLLM::Cost.from_h({} of String => JSON::Any)

      cost.total.should be_nil
      cost.tokens?.should be_false
    end

    it "trusts a recorded total even when components are missing" do
      cost = CrystalLLM::Cost.from_h({"total" => 0.005})

      cost.total.should eq(0.005)
      cost.tokens?.should be_true
    end

    it "flags components that had tokens but no recorded cost" do
      cost = CrystalLLM::Cost.from_h({"input" => 0.001}, tokens: tokens(input: 10, output: 5))

      cost.missing?(Component::Output).should be_true
      cost.total.should be_nil
    end
  end

  describe "incomplete aggregates" do
    it "reports no total when one attempt is still unpriced" do
      cost = CrystalLLM::Cost.aggregate([cost(tokens(input: 10), standard_model)], complete: false)

      cost.input.not_nil!.should be_close(0.00001, EPSILON)
      cost.total.should be_nil
    end
  end

  describe "model resolution" do
    it "prices against a model looked up by id" do
      id = CrystalLLM.models.find! { |model| (model.pricing.text_tokens.input || 0.0) > 0 }.id
      cost(tokens(input: 1_000_000), id).input.not_nil!.should be > 0
    end

    it "reports nothing for a model id it cannot find" do
      cost = cost(tokens(input: 1_000), "no-such-model-12345")

      cost.input.should be_nil
      cost.total.should be_nil
    end
  end

  describe "non-text pricing categories" do
    audio_pricing = %({"audio_tokens": {"standard": {"input_per_million": 4.0, "output_per_million": 8.0}}})

    it "prices a named category" do
      cost = cost(tokens(input: 1_000_000, output: 1_000_000), priced(audio_pricing), category: :audio_tokens)

      cost.input.should eq(4.0)
      cost.output.should eq(8.0)
    end

    it "reports nothing for a category the pricing does not know" do
      cost(tokens(input: 1_000), priced(audio_pricing), category: :video_tokens).input.should be_nil
    end
  end

  describe "#to_h" do
    it "omits the components that were never priced" do
      cost(tokens(input: 1_000), standard_model).to_h.keys.should eq(["input", "total"])
    end
  end

  describe "pricing tiers" do
    tiered = %({"text_tokens": {
      "standard": {"input_per_million": 4.0, "output_per_million": 8.0, "cache_write_input_per_million": 5.0},
      "batch": {"input_per_million": 2.0, "output_per_million": 4.0},
      "long_context": {"input_per_million": 6.0, "output_per_million": 12.0, "cache_write_input_per_million": 7.0},
      "long_context_threshold": 1000}})

    it "prices a batch request at the batch rates" do
      cost = cost(tokens(input: 500, output: 500), priced(tiered), tier: "batch")

      cost.input.not_nil!.should be_close(0.001, EPSILON)
      cost.output.not_nil!.should be_close(0.002, EPSILON)
    end

    it "counts cache writes toward the long-context prompt threshold" do
      cost = cost(tokens(input: 600, output: 100, cache_write: 600), priced(tiered))

      cost.input.not_nil!.should be_close(0.0036, EPSILON)
      cost.cache_write.not_nil!.should be_close(0.0042, EPSILON)
      cost.output.not_nil!.should be_close(0.0012, EPSILON)
    end
  end

  describe "thinking pricing" do
    it "prices thinking tokens when the model lists a reasoning price but no output price" do
      reasoning_only = priced(%({"text_tokens": {"standard": {"reasoning_output_per_million": 3.0}}}))
      cost = cost(tokens(thinking: 1_000), reasoning_only)

      cost.thinking.not_nil!.should be_close(0.003, EPSILON)
      cost.total.not_nil!.should be_close(0.003, EPSILON)
    end
  end

  describe "zero token counts" do
    it "costs nothing for zero tokens even when the model has no price" do
      cost = cost(tokens(input: 0, output: 0), nil)

      cost.input.should eq(0.0)
      cost.total.should eq(0.0)
    end
  end

  describe "image token details" do
    it "prices image input at the image rate when the model has no text input rate" do
      model = priced(%({"images": {"standard": {"input_per_million": 10.0, "output_per_million": 40.0}}}))
      cost = cost(tokens(input: 250, output: 50), model, category: :images,
        input_details: {"text_tokens" => 0, "image_tokens" => 250})

      cost.input.not_nil!.should be_close(0.0025, EPSILON)
      cost.total.not_nil!.should be_close(0.0045, EPSILON)
    end

    it "leaves image input unknown when an input part has no price" do
      model = priced(%({"images": {"standard": {"output_per_million": 40.0}}}))
      cost = cost(tokens(input: 250, output: 50), model, category: :images,
        input_details: json_hash(%({"text_tokens": 100, "image_tokens": 150})))

      cost.input.should be_nil
      cost.output.not_nil!.should be_close(0.002, EPSILON)
      cost.total.should be_nil
    end

    it "prices image input at the text rate without input details" do
      model = priced(%({"images": {"standard": {"output_per_million": 40.0}},
        "text_tokens": {"standard": {"input_per_million": 4.0}}}))

      cost(tokens(input: 250, output: 50), model, category: :images).input.not_nil!.should be_close(0.001, EPSILON)
    end

    it "prices output for the singular image category at the image rate" do
      model = priced(%({"images": {"standard": {"output_per_million": 40.0}},
        "text_tokens": {"standard": {"output_per_million": 8.0}}}))

      cost(tokens(input: 250, output: 50), model, category: :image).output.not_nil!.should be_close(0.002, EPSILON)
    end

    it "prices image and text output parts at their own rates" do
      model = priced(%({"images": {"standard": {"output_per_million": 30.0}},
        "text_tokens": {"standard": {"output_per_million": 7.5}}}))
      cost = cost(tokens(output: 3_866), model, category: :images,
        output_details: {"text_tokens" => 2_746, "image_tokens" => 1_120})

      cost.output.not_nil!.should be_close(0.054195, EPSILON)
      cost.total.not_nil!.should be_close(0.054195, EPSILON)
    end

    it "ignores input details for text tokens" do
      model = priced(%({"images": {"standard": {"input_per_million": 10.0}},
        "text_tokens": {"standard": {"input_per_million": 4.0}}}))
      cost = cost(tokens(input: 250, output: 50), model, category: :text_tokens,
        input_details: {"text_tokens" => 100, "image_tokens" => 150})

      cost.input.not_nil!.should be_close(0.001, EPSILON)
    end
  end

  describe "billing units" do
    it "prices characters, audio seconds, and search units per million" do
      model = priced(%({"characters": {"standard": {"input_per_million": 30.0}},
        "audio_seconds": {"standard": {"input_per_million": 100.0}},
        "search_units": {"standard": {"input_per_million": 2000.0}}}), provider: "vertexai")
      cost = cost(tokens(characters: 1_000, audio_seconds: 60, search_units: 2), model)

      cost.characters.not_nil!.should be_close(0.03, 1e-12)
      cost.audio_seconds.not_nil!.should be_close(0.006, 1e-12)
      cost.search_units.not_nil!.should be_close(0.004, 1e-12)
      cost.total.not_nil!.should be_close(0.04, 1e-12)
      cost.to_h.keys.should eq(["characters", "audio_seconds", "search_units", "total"])
    end

    it "is unknown, not free, when the registry has no price for the unit" do
      cost = cost(tokens(characters: 1_000), priced("{}"))

      cost.characters.should be_nil
      cost.total.should be_nil
      cost.tokens?.should be_true
    end

    it "prices batch units at the batch rate" do
      model = priced(%({"characters": {"standard": {"input_per_million": 30.0}, "batch": {"input_per_million": 15.0}}}))

      cost(tokens(characters: 1_000), model, tier: :batch).total.not_nil!.should be_close(0.015, 1e-12)
    end

    it "keeps a stored unit cost through from_h and aggregate" do
      model = priced(%({"search_units": {"standard": {"input_per_million": 2000.0}}}))
      usage = tokens(search_units: 1)
      restored = CrystalLLM::Cost.from_h(cost(usage, model).to_h, tokens: usage)
      unpriced = cost(usage, priced("{}"))

      restored.search_units.not_nil!.should be_close(0.002, 1e-12)
      CrystalLLM::Cost.aggregate([restored, restored]).total.not_nil!.should be_close(0.004, 1e-12)
      CrystalLLM::Cost.aggregate([restored, unpriced]).total.should be_nil
    end
  end

  it "inspects as its breakdown" do
    cost(tokens(input: 1_000_000), standard_model).inspect.should eq("#<CrystalLLM::Cost input: 1.0, total: 1.0>")
  end
end
