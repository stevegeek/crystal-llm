# ported from spec/ruby_llm/transcription_chunk_spec.rb @ ruby_llm 2.3.0

require "./spec_helper"

# ruby_llm specifies the mapping of provider events onto chunk types with
# its protocols; that mapping is covered by each protocol's own specs.
describe CrystalLLM::TranscriptionChunk do
  it "keeps the text of a delta" do
    chunk = CrystalLLM::TranscriptionChunk.new(type: :delta, delta: "Hi")

    {chunk.type, chunk.delta, chunk.delta?}.should eq({"delta", "Hi", true})
  end

  it "keeps the segment and the final text on their chunks" do
    segment = CrystalLLM::TranscriptionChunk.new(type: :segment, segment: {"text" => "Hi"})
    done = CrystalLLM::TranscriptionChunk.new(type: :done, text: "Hi")

    (segment.segment == {"text" => "Hi"}).should be_true
    done.done?.should be_true
    done.text.should eq("Hi")
    done.delta?.should be_false
  end

  it "leaves the type of an event CrystalLLM does not normalize as nil" do
    chunk = CrystalLLM::TranscriptionChunk.new(type: nil, raw: {"type" => "transcript.text.logprobs"})

    chunk.type.should be_nil
    chunk.raw.should eq(JSON.parse(%({"type": "transcript.text.logprobs"})))
  end

  it "names every type with a String" do
    [CrystalLLM::TranscriptionChunk::DELTA, CrystalLLM::TranscriptionChunk::PARTIAL,
     CrystalLLM::TranscriptionChunk::SEGMENT, CrystalLLM::TranscriptionChunk::DONE]
      .should eq(%w[delta partial segment done])
  end

  it "answers partial? and done? from the type" do
    CrystalLLM::TranscriptionChunk.new(type: :partial).partial?.should be_true
    CrystalLLM::TranscriptionChunk.new(type: "done").done?.should be_true
    CrystalLLM::TranscriptionChunk.new(type: :delta).partial?.should be_false
  end

  it "inspects on one line" do
    CrystalLLM::TranscriptionChunk.new(type: :delta, delta: "Hi").inspect
      .should eq(%(#<CrystalLLM::TranscriptionChunk type: "delta", delta: "Hi">))
  end
end
