# Crystal-only: the suite compiles with a Hash subclass declared
# (spec/support/hash_subclass.cr), as a Marten program has one; these
# examples reach the sites that build Tuples holding a Hash for it.

require "./spec_helper"

describe "a program with a Hash subclass" do
  it "declares the subclass" do
    params = HashSubclassSpecParameters.new
    params["id"] = 1_i64
    params.should be_a(Hash(String, String | Int64 | Nil))
  end

  it "builds a Model, reading context tiers from its cost metadata" do
    model = CrystalLLM::Model.new(JSON.parse(%({
      "id": "tiered-1", "provider": "fake",
      "pricing": {"text_tokens": {"standard": {"input_per_million": 1.0}}},
      "metadata": {"cost": {"input": 1.0, "tiers": [
        {"input": 2.0, "tier": {"type": "context", "size": 1000}},
        {"input": 4.0, "tier": {"type": "context", "size": 5000}}]}}})).as_h)

    model.cost_for(CrystalLLM::Tokens.new(input: 2_000)).input.not_nil!.should be_close(0.004, 1e-12)
    model.cost_for(CrystalLLM::Tokens.new(input: 10_000)).input.not_nil!.should be_close(0.04, 1e-12)
  end

  it "returns the context tiers as typed pairs" do
    cost = JSON.parse(%({"tiers": [
      {"input": 2.0, "output": 3.0, "tier": {"type": "context", "size": 1000}},
      {"tier": {"type": "context", "size": 2000}},
      {"input": 9.0, "tier": {"type": "batch"}}]})).as_h

    CrystalLLM::Model::PricingCategory.context_tiers_from_cost(cost).should eq([
      {1000_i64, {"input_per_million" => JSON::Any.new(2.0), "output_per_million" => JSON::Any.new(3.0)}},
    ])
    CrystalLLM::Model::PricingCategory.context_tiers_from_cost(nil).should be_empty
  end
end
