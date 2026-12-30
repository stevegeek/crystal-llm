# ported from spec/ruby_llm/protocols/cohere/transcription_spec.rb @ ruby_llm 2.3.0.
# Fixtures follow the multipart request and response published at
# https://docs.cohere.com/reference/create-audio-transcription.

require "../cohere_helper"

private def protocol
  CohereSpec.protocol(nil)
end

private def file_part
  CrystalLLM::Transport::Multipart::FilePart.new(IO::Memory.new("RIFF"), "audio/wav", "ruby.wav")
end

private def render(part = file_part, language : CrystalLLM::Transcription::Language? = "en",
                   **options) : CrystalLLM::Transport::Multipart::Form
  protocol.render_transcription_payload(part, **options, model: "cohere-transcribe-03-2026", language: language)
    .as(CrystalLLM::Transport::Multipart::Form)
end

private def parse(body) : CrystalLLM::Transcription
  protocol.parse_transcription_response(CohereSpec.response(body), model: "cohere-transcribe-03-2026")
end

describe CrystalLLM::Protocols::Cohere::Transcription do
  describe "#transcription_url" do
    it "posts to the v2 audio transcriptions endpoint" do
      protocol.transcription_url.should eq("v2/audio/transcriptions")
    end
  end

  describe "#render_transcription_payload" do
    it "renders the multipart fields Cohere requires, the file last" do
      part = file_part
      payload = render(part)

      payload.keys.should eq(%w[model language file])
      payload["model"].should eq("cohere-transcribe-03-2026")
      payload["language"].should eq("en")
      payload["file"].as(CrystalLLM::Transport::Multipart::FilePart).should be(part)
    end

    # Cohere requires a language and does no automatic detection.
    it "defaults the required language" do
      render(language: nil)["language"].should eq("en")
    end

    it "passes temperature through" do
      render(temperature: 0.2)["temperature"].should eq(0.2)
    end

    it "drops the options Cohere Transcribe does not support" do
      payload = render(format: "verbose_json", speaker_names: ["Alice"], prompt: "Ruby")

      payload.keys.sort.should eq(%w[file language model])
    end

    it "names the options it has no way to carry" do
      protocol.rejected_options("transcribe").should eq(%w[format prompt speaker_names speaker_references])
      protocol.rejected_options("embed").should eq(%w[title])
      protocol.rejected_options("paint").should be_empty
    end

    it "merges provider options before the file" do
      payload = render(provider_options: JSON.parse(%({"priority": 1})).as_h)

      payload["priority"].should eq(1)
      payload.keys.last.should eq("file")
    end
  end

  describe "#parse_transcription_response" do
    it "reads the transcript" do
      transcription = parse({text: "Hello, this is a sample transcription of the audio file."})

      transcription.text.should eq("Hello, this is a sample transcription of the audio file.")
      transcription.model.should eq("cohere-transcribe-03-2026")
    end

    it "reads a transcript sent as plain text" do
      parse("Ruby").text.should eq("Ruby")
    end

    # The documented response carries the transcript alone.
    it "reports no timestamps, segments, or speakers" do
      transcription = parse({text: "Ruby"})

      transcription.segments.should be_nil
      transcription.words.should be_nil
      transcription.duration.should be_nil
    end
  end

  it "uploads the audio through the provider, after the fields" do
    CohereSpec.with_server(FakeLLM.json(%({"text": "Ruby"}))) do |provider, requests|
      audio = CrystalLLM::Attachment.new(IO::Memory.new("RIFF....WAVEfmt "), filename: "ruby.wav")
      transcription = provider.transcribe(audio, model: CohereSpec.model("cohere-transcribe-03-2026"), language: nil)

      requests.first.resource.should eq("/v2/audio/transcriptions")
      requests.first.headers["Content-Type"].should start_with("multipart/form-data")
      body = requests.first.body
      body.index!(%(name="language")).should be < body.index!(%(name="file"))
      body.should contain(%(filename="ruby.wav"))
      transcription.text.should eq("Ruby")
    end
  end
end
