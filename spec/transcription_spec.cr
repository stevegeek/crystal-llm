# ported from spec/ruby_llm/transcription_spec.rb @ ruby_llm 2.3.0

require "./spec_helper"
require "./support/fake_operations"

describe CrystalLLM::Transcription do
  describe "#tokens and #cost" do
    it "reports the usage it was built with" do
      transcription = CrystalLLM::Transcription.new(text: "Hi", model: "an-unknown-model", language: "en",
        duration: 12, input_tokens: 10, output_tokens: 4, audio_seconds: 12.5, reported_cost: 0.002)

      transcription.tokens.input.should eq(10)
      transcription.tokens.output.should eq(4)
      transcription.tokens.audio_seconds.should eq(12.5)
      transcription.cost.total.should eq(0.002)
      {transcription.language, transcription.duration}.should eq({"en", 12.0})
      transcription.inspect
        .should eq(%(#<CrystalLLM::Transcription text: "Hi", model: "an-unknown-model", language: "en", duration: 12.0>))
    end

    it "has unknown usage when the provider reports none" do
      transcription = CrystalLLM::Transcription.new(text: "Hi", model: "an-unknown-model")

      transcription.tokens.to_h.should be_empty
      transcription.cost.total.should be_nil
    end
  end

  describe ".transcribe" do
    it "can transcribe audio" do
      reply = FakeLLM.json({text: "Welcome to the meeting", language: "en", duration: 3.5,
                            segments: [{text: "Welcome", start: 0.0, end: 1.2, speaker: "A"}],
                            words: [{word: "Welcome", start: 0.0, end: 0.4}], usage: {input: 9, output: 4, seconds: 3.5}})
      FakeOps.with_server(reply) do |requests|
        transcription = CrystalLLM.transcribe(IO::Memory.new("audio bytes"), model: "stt-1", provider: :fakeops)

        transcription.text.should eq("Welcome to the meeting")
        transcription.model.should eq("stt-1")
        transcription.language.should eq("en")
        transcription.duration.should eq(3.5)
        transcription.segments.try(&.map { |segment| {segment.text, segment.speaker, segment.end} })
          .should eq([{"Welcome", "A", 1.2}])
        transcription.words.try(&.first.text).should eq("Welcome")
        transcription.tokens.audio_seconds.should eq(3.5)
        {requests.first.method, requests.first.resource}.should eq({"POST", "/v1/transcriptions"})
        requests.first.headers["Content-Type"].should start_with("multipart/form-data")
        requests.first.body.should contain("audio bytes")
      end
    end

    it "can transcribe a file given by its path, with a language hint" do
      path = File.tempname("transcription", ".wav")
      File.write(path, "wav bytes")
      begin
        FakeOps.with_server(FakeLLM.json({text: "Hola"})) do |requests|
          CrystalLLM.transcribe(path, model: "stt-1", provider: :fakeops, language: "es", prompt: "Nombres",
            temperature: 0, format: "text").text.should eq("Hola")

          body = requests.first.body
          body.should contain("wav bytes")
          %w[es Nombres text].each { |value| body.should contain(value) }
          body.should contain(%(name="temperature"))
        end
      ensure
        File.delete(path)
      end
    end

    it "uses the default transcription model" do
      FakeOps.with_server(FakeLLM.json({text: "Hi"})) do |requests|
        CrystalLLM.config.default_transcription_model = "default-stt"

        CrystalLLM::Transcription.transcribe(IO::Memory.new("audio"), provider: :fakeops).model.should eq("default-stt")
        requests.first.body.should contain("default-stt")
      end
    end

    it "labels speakers when speaker names and references are given" do
      FakeOps.with_server(FakeLLM.json({text: "Hi"})) do |requests|
        CrystalLLM.transcribe(IO::Memory.new("audio"), model: "stt-1", provider: :fakeops,
          speaker_names: ["Alice", "Bob"], speaker_references: [IO::Memory.new("a"), IO::Memory.new("b")])

        requests.first.body.should contain("Alice,Bob")
        requests.first.body.should contain(%(name="references"))
      end
    end

    it "requests word timestamps with the shared keyword" do
      FakeOps.with_server(FakeLLM.json({text: "Hi"})) do |requests|
        CrystalLLM.transcribe(IO::Memory.new("audio"), model: "stt-1", provider: :fakeops, timestamps: :word)

        requests.first.body.should contain(%(name="timestamps"))
      end
    end

    it "rejects a timestamp granularity the provider does not take" do
      FakeOps.configure

      expect_raises(ArgumentError, "fakeops supports word timestamps only") do
        CrystalLLM.transcribe(IO::Memory.new("audio"), model: "stt-1", provider: :fakeops, timestamps: :character)
      end
    end

    it "streams the transcript to a block and still returns it" do
      events = {events: [{type: "partial", text: "Wel"}, {type: "delta", delta: "Welcome"},
                         {type: "segment", segment: {text: "Welcome", speaker: "A"}},
                         {type: "done", text: "Welcome"}]}
      FakeOps.with_server(FakeLLM.json(events)) do |_requests|
        chunks = [] of CrystalLLM::TranscriptionChunk

        transcription = CrystalLLM.transcribe(IO::Memory.new("audio"), model: "stt-1", provider: :fakeops) do |chunk|
          chunks << chunk
        end

        transcription.text.should eq("Welcome")
        chunks.map(&.type).should eq(%w[partial delta segment done])
        chunks[0].partial?.should be_true
        chunks[2].segment.try(&.speaker).should eq("A")
        chunks[3].done?.should be_true
      end
    end

    it "takes the chunk handler as a Proc" do
      FakeOps.with_server(FakeLLM.json({events: [{type: "done", text: "Hi"}]})) do |_requests|
        types = [] of String?
        handler = ->(chunk : CrystalLLM::TranscriptionChunk) { types << chunk.type; nil }

        CrystalLLM::Transcription.transcribe(IO::Memory.new("audio"), model: "stt-1", provider: :fakeops,
          on_chunk: handler).text.should eq("Hi")
        types.should eq(["done"])
      end
    end

    it "raises for providers that do not stream transcriptions" do
      FakeLLM.register
      CrystalLLM.config.fake_api_key = "fake-key"

      expect_raises(CrystalLLM::Error, /doesn't support/) do
        CrystalLLM.transcribe(IO::Memory.new("audio"), model: "fake-1", provider: :fake,
          assume_model_exists: true) { |_chunk| }
      end
    end

    it "validates model existence" do
      expect_raises(CrystalLLM::ModelNotFoundError) do
        CrystalLLM.transcribe(IO::Memory.new("audio"), model: "invalid-transcription-model")
      end
    end

    it "records the usage of the request" do
      FakeOps.with_server(FakeLLM.json({text: "Hi", usage: {input: 9, output: 4}})) do |_requests|
        recorder = FakeOps.record

        transcription = CrystalLLM.transcribe(IO::Memory.new("audio"), model: "stt-1", provider: :fakeops)

        usage = recorder.event("usage.crystal_llm").payload
        {usage["operation"], usage["status"]}.should eq({"transcription", "succeeded"})
        transcription.tokens.input.should eq(9)
        transcription.crystal_llm_usage_entries.size.should eq(1)
      end
    end
  end

  it "sends a language hint as languages to a model that takes a list" do
    handler = ->(context : HTTP::Server::Context, _count : Int32) do
      TransportSpec.json(context, 200, %({"text": "Ruby is the best language."}))
    end
    TransportSpec.with_server(handler) do |base, requests|
      CrystalLLM::Provider.register(:openai, CrystalLLM::Providers::OpenAI)
      CrystalLLM.config.openai_api_key = "test"
      CrystalLLM.config.openai_api_base = "#{base}/v1"

      transcription = CrystalLLM.transcribe(IO::Memory.new("audio"), model: "gpt-transcribe", provider: :openai,
        language: "en", assume_model_exists: true)

      transcription.text.should eq("Ruby is the best language.")
      requests.first.body.should match(/name="languages\[\]"\r\n(?:[^\r\n]+\r\n)*\r\nen\r\n/)
      requests.first.body.should_not contain(%(name="language"))

      context = CrystalLLM.context { |config| config.openai_api_base = "#{base}/v1" }
      context.transcribe(IO::Memory.new("audio"), model: "gpt-transcribe", provider: :openai, language: %w[en fr],
        assume_model_exists: true)

      requests.last.body.scan(/name="languages\[\]"\r\n(?:[^\r\n]+\r\n)*\r\n(\w+)\r\n/).map(&.[1]).should eq(%w[en fr])
    end
  end
end
