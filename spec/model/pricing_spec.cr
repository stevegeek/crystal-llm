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

  describe ".overridden" do
    it "sets the standard prices without changing the data it was given" do
      data = json_hash(%({"text_tokens": {"standard": {"input_per_million": 3, "output_per_million": 15},
        "batch": {"input_per_million": 1.5}}}))
      overridden = CrystalLLM::Model::Pricing.overridden(data, {"input" => 1.0, "search_units" => 2000.0})

      overridden.should eq(json_hash(%({"text_tokens": {"standard": {"input_per_million": 1.0, "output_per_million": 15},
        "batch": {"input_per_million": 1.5}}, "search_units": {"standard": {"input_per_million": 2000.0}}})))
      data["text_tokens"].as_h["standard"].as_h["input_per_million"].should eq(JSON::Any.new(3_i64))
    end

    it "keeps a reasoning price that differs from the output price" do
      data = json_hash(%({"text_tokens": {"standard": {"output_per_million": 15, "reasoning_output_per_million": 20}}}))
      overridden = CrystalLLM::Model::Pricing.overridden(data, {"output" => 4.0})

      overridden["text_tokens"].as_h["standard"].as_h["reasoning_output_per_million"].should eq(JSON::Any.new(20_i64))
    end
  end
end
