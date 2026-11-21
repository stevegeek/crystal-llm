# Crystal-only: Model::PricingCategory.

require "../spec_helper"

private def category(text : String) : CrystalLLM::Model::PricingCategory
  CrystalLLM::Model::PricingCategory.new(json_hash(text))
end

describe CrystalLLM::Model::PricingCategory do
  it "builds the tiers that have prices" do
    pricing = category(%({"standard": {"input_per_million": 3, "output_per_million": 15},
      "batch": {"input_per_million": 1.5}, "long_context": {"input_per_million": null}}))

    pricing.standard.not_nil!.input_per_million.should eq(3.0)
    pricing.batch.not_nil!.input_per_million.should eq(1.5)
    pricing.long_context.should be_nil
    pricing.long_context_threshold.should be_nil
  end

  it "reads the standard-tier prices" do
    pricing = category(%({"standard": {"input_per_million": 3, "output_per_million": 15,
      "cache_read_input_per_million": 0.3, "cache_write_input_per_million": 3.75, "reasoning_output_per_million": 20}}))

    pricing.input.should eq(3.0)
    pricing.output.should eq(15.0)
    pricing.cache_read_input.should eq(0.3)
    pricing.cache_write_input.should eq(3.75)
    pricing.reasoning_output.should eq(20.0)
  end

  it "is empty without data" do
    pricing = CrystalLLM::Model::PricingCategory.new
    pricing.standard.should be_nil
    pricing.input.should be_nil
    pricing.tier_for(1_000_000).should be_nil
    pricing.to_h.should be_empty
  end

  describe "#tier_for" do
    it "uses long-context rates above the threshold only" do
      pricing = category(%({"standard": {"input_per_million": 5}, "long_context": {"input_per_million": 10},
        "long_context_threshold": "272000"}))

      pricing.long_context_threshold.should eq(272_000)
      pricing.tier_for(272_000).should be(pricing.standard)
      pricing.tier_for(272_001).should be(pricing.long_context)
    end

    it "picks the tier of the largest context size the prompt exceeds" do
      pricing = category(%({"standard": {"input_per_million": 1},
        "context_tiers": [[1000, {"input_per_million": 2}], [5000, {"input_per_million": 4}]]}))

      pricing.tier_for(1_000).not_nil!.input_per_million.should eq(1.0)
      pricing.tier_for(1_001).not_nil!.input_per_million.should eq(2.0)
      pricing.tier_for(9_000).not_nil!.input_per_million.should eq(4.0)
    end

    it "keeps explicit long-context rates over a context tier of the same size" do
      pricing = category(%({"standard": {"input_per_million": 1}, "long_context": {"input_per_million": 9},
        "long_context_threshold": 1000, "context_tiers": [[1000, {"input_per_million": 2}]]}))

      pricing.tier_for(2_000).not_nil!.input_per_million.should eq(9.0)
    end
  end

  it "returns its tiers and threshold, omitting what is absent" do
    pricing = category(%({"standard": {"input_per_million": 5}, "long_context": {"input_per_million": 10},
      "long_context_threshold": 272000, "context_tiers": [[1000, {"input_per_million": 2}]]}))

    pricing.to_h.should eq(json_hash(%({"standard": {"input_per_million": 5},
      "long_context": {"input_per_million": 10}, "long_context_threshold": 272000})))
  end

  describe ".long_context_from_cost" do
    it "reads the first context tier" do
      cost = json_hash(%({"input": 5, "tiers": [
        {"input": 1, "tier": {"type": "volume", "size": 5}},
        {"input": 10, "output": 45, "cache_read": 1, "tier": {"type": "context", "size": 272000}}]}))

      rates, threshold = CrystalLLM::Model::PricingCategory.long_context_from_cost(cost)
      rates.should eq(json_hash(
        %({"input_per_million": 10, "output_per_million": 45, "cache_read_input_per_million": 1})
      ))
      threshold.should eq(272_000)
    end

    it "falls back to context_over_200k" do
      rates, threshold = CrystalLLM::Model::PricingCategory.long_context_from_cost(
        json_hash(%({"context_over_200k": {"input": 6, "output": 22.5}}))
      )
      rates.should eq(json_hash(%({"input_per_million": 6, "output_per_million": 22.5})))
      threshold.should eq(200_000)
    end

    it "finds nothing in a cost without a context tier" do
      CrystalLLM::Model::PricingCategory.long_context_from_cost(nil).should eq({nil, nil})
      CrystalLLM::Model::PricingCategory.long_context_from_cost(json_hash(%({"input": 5}))).should eq({nil, nil})
      CrystalLLM::Model::PricingCategory.long_context_from_cost(
        json_hash(%({"tiers": [{"tier": {"type": "context", "size": 10}}]}))
      ).should eq({nil, nil})
    end
  end

  describe ".context_tiers_from_cost" do
    it "lists every context tier that has a size and rates" do
      cost = json_hash(%({"tiers": [
        {"input": 2, "tier": {"type": "context", "size": 1000}},
        {"input": 3, "tier": {"type": "context"}},
        {"tier": {"type": "context", "size": 3000}},
        {"input": 4, "tier": {"type": "context", "size": 5000}}]}))

      CrystalLLM::Model::PricingCategory.context_tiers_from_cost(cost).should eq([
        {1000_i64, json_hash(%({"input_per_million": 2}))},
        {5000_i64, json_hash(%({"input_per_million": 4}))},
      ])
    end
  end
end
