# ported from spec/ruby_llm/composition_chunk_spec.rb @ ruby_llm 2.3.0

require "./spec_helper"

describe CrystalLLM::CompositionChunk do
  it "holds binary audio with its format" do
    chunk = CrystalLLM::CompositionChunk.new(data: "abc", format: "opus")

    chunk.to_blob.should eq("abc".to_slice)
    chunk.format.should eq("opus")
    chunk.mime_type.should eq("audio/opus")
    chunk.inspect.should eq(%(#<CrystalLLM::CompositionChunk format: "opus", data: "3 bytes">))
  end
end
