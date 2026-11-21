# Crystal-only: Model::PricingTier.

require "../spec_helper"

describe CrystalLLM::Model::PricingTier do
  it "reads each price, and nil for a missing one" do
    tier = CrystalLLM::Model::PricingTier.new(json_hash(%({"input_per_million": 3, "output_per_million": 15.5,
      "cache_read_input_per_million": 0.3, "cache_write_input_per_million": 3.75, "reasoning_output_per_million": null})))

    tier.input_per_million.should eq(3.0)
    tier.output_per_million.should eq(15.5)
    tier.cache_read_input_per_million.should eq(0.3)
    tier.cache_write_input_per_million.should eq(3.75)
    tier.reasoning_output_per_million.should be_nil
    tier.price("output_per_million").should eq(15.5)
    tier.price("unknown").should be_nil
  end

  it "keeps a zero price: the usage is free" do
    tier = CrystalLLM::Model::PricingTier.new(json_hash(%({"input_per_million": 0})))
    tier.input_per_million.should eq(0.0)
    tier.to_h.should eq(json_hash(%({"input_per_million": 0})))
  end

  it "returns its prices as the registry wrote them, without the missing ones" do
    tier = CrystalLLM::Model::PricingTier.new(json_hash(%({"input_per_million": 3, "output_per_million": null})))
    tier.to_h.should eq(json_hash(%({"input_per_million": 3})))
    tier.to_h.to_json.should eq(%({"input_per_million":3}))
  end

  it "names the price readers" do
    CrystalLLM::Model::PricingTier::ATTRIBUTES.should eq(%w[
      input_per_million output_per_million cache_read_input_per_million cache_write_input_per_million
      reasoning_output_per_million
    ])
  end
end
