# ported from spec/ruby_llm/transcription/segment_spec.rb @ ruby_llm 2.3.0

require "../spec_helper"

private def segment
  CrystalLLM::Transcription::Segment.new(json_hash(%({"text": "Hello", "speaker": "A", "start": 1.5, "end": 2.0,
    "id": 7})))
end

describe CrystalLLM::Transcription::Segment do
  it "reads what providers share" do
    {segment.text, segment.speaker, segment.start, segment.end}.should eq({"Hello", "A", 1.5, 2.0})
  end

  it "reads a word and a Deepgram utterance as text" do
    CrystalLLM::Transcription::Segment.new({"word" => "Hi"}).text.should eq("Hi")
    CrystalLLM::Transcription::Segment.new({"transcript" => "Hi there"}).text.should eq("Hi there")
  end

  it "reads an ElevenLabs speaker id as the speaker" do
    CrystalLLM::Transcription::Segment.new({speaker_id: "speaker_0"}).speaker.should eq("speaker_0")
  end

  it "keeps Hash reads working" do
    segment["id"].should eq(7)
    segment[:speaker].should eq("A")
    segment["missing"].should be_nil
    segment.fetch("text", nil).should eq("Hello")
    segment.fetch("missing", nil).should be_nil
    segment.fetch("missing") { |key| "no #{key}" }.should eq("no missing")
    expect_raises(KeyError) { segment.fetch("missing") }
    segment.has_key?("id").should be_true
    segment.key?(:text).should be_true
    segment.to_h["start"].should eq(1.5)
    segment.to_hash.should eq(segment.to_h)
    segment.key?("missing").should be_false
  end

  it "compares equal to the Hash it holds" do
    segment.to_h["id"].should eq(7)
    (segment == segment.to_h).should be_true
    (segment == segment).should be_true
    (segment == {"text" => "Bye"}).should be_false
    (segment == JSON::Any.new(7_i64)).should be_false
    (segment == JSON::Any.new(segment.to_h)).should be_true
  end

  it "wraps a list once and leaves nil alone" do
    wrapped = CrystalLLM::Transcription::Segment.wrap([{"text" => "Hi"}])

    CrystalLLM::Transcription::Segment.wrap(wrapped).first.text.should eq("Hi")
    CrystalLLM::Transcription::Segment.wrap(JSON.parse(%([{"text": "Hi"}]))).try(&.first.text).should eq("Hi")
    CrystalLLM::Transcription::Segment.wrap(nil).should be_nil
  end

  it "inspects on one line" do
    segment.inspect.should contain(%(text: "Hello"))
    segment.inspect.should contain("end: 2.0")
  end

  describe "on results" do
    it "wraps the segments and words of a Transcription" do
      transcription = CrystalLLM::Transcription.new(text: "Hi", model: "gpt-4o-transcribe-diarize",
        segments: [{"text" => "Hi"}], words: [{"word" => "Hi"}])

      transcription.segments.try(&.first.text).should eq("Hi")
      transcription.words.try(&.first.text).should eq("Hi")
    end

    it "keeps nil when the provider returned neither" do
      transcription = CrystalLLM::Transcription.new(text: "Hi", model: "gpt-4o-transcribe-diarize")

      {transcription.segments, transcription.words}.should eq({nil, nil})
    end

    it "wraps the segment of a TranscriptionChunk" do
      chunk = CrystalLLM::TranscriptionChunk.new(type: :segment, segment: {"speaker" => "A", "text" => "Hi"})

      chunk.segment.try(&.speaker).should eq("A")
      chunk.segment?.should be_true
      CrystalLLM::TranscriptionChunk.new(type: :delta, delta: "Hi").segment?.should be_false
    end
  end
end
