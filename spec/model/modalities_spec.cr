# Crystal-only: Model::Modalities.

require "../spec_helper"

describe CrystalLLM::Model::Modalities do
  it "reads input and output as arrays of Strings" do
    modalities = CrystalLLM::Model::Modalities.new(json_hash(%({"input": ["text", "image"], "output": ["text"]})))
    modalities.input.should eq(%w[text image])
    modalities.output.should eq(%w[text])
  end

  it "treats a missing side as empty and a scalar as one element" do
    modalities = CrystalLLM::Model::Modalities.new(json_hash(%({"input": "text", "output": null})))
    modalities.input.should eq(%w[text])
    modalities.output.should be_empty
    CrystalLLM::Model::Modalities.new(json_hash("{}")).input.should be_empty
  end

  it "returns a Hash with input and output keys" do
    modalities = CrystalLLM::Model::Modalities.new(input: %w[text], output: %w[embeddings])
    modalities.to_h.should eq(json_hash(%({"input": ["text"], "output": ["embeddings"]})))
  end
end
