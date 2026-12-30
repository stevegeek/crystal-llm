# Crystal-only: Model::Pricing.

require "../spec_helper"

describe CrystalLLM::Model::Pricing do
  it "groups prices by category and answers an empty category for the rest" do
    pricing = CrystalLLM::Model::Pricing.new(json_hash(%({
      "text_tokens": {"standard": {"input_per_million": 3}},
      "images": {"standard": {"output_per_million": 40}},
      "audio_tokens": {"standard": {"input_per_million": 4}},
      "embeddings": {"standard": {"input_per_million": 0.02}},
      "characters": {"standard": {"input_per_million": 30}},
      "audio_seconds": {"standard": {"input_per_million": 100}},
      "search_units": {"standard": {"input_per_million": 2000}},
      "unknown": {"standard": {"input_per_million": 1}}})))

    pricing.text_tokens.input.should eq(3.0)
    pricing.images.output.should eq(40.0)
    pricing.audio_tokens.input.should eq(4.0)
    pricing.embeddings.input.should eq(0.02)
    pricing.characters.input.should eq(30.0)
    pricing.audio_seconds.input.should eq(100.0)
    pricing.search_units.input.should eq(2000.0)
    pricing.category?("images").not_nil!.output.should eq(40.0)
    pricing.category?("unknown").should be_nil
    pricing.to_h.keys.should eq(CrystalLLM::Model::Pricing::CATEGORIES)
  end

  it "leaves out categories whose tiers hold no price" do
    pricing = CrystalLLM::Model::Pricing.new(json_hash(%({
      "text_tokens": {"standard": {"input_per_million": null}, "batch": {}},
      "images": {"standard": {"input_per_million": 0}}})))

    pricing.text_tokens.standard.should be_nil
    pricing.to_h.should eq(json_hash(%({"images": {"standard": {"input_per_million": 0}}})))
  end
end
