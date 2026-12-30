# ported from spec/ruby_llm/providers/xai/transcription_spec.rb @ ruby_llm 2.3.0.

require "../../spec_helper"
require "../../support/xai_provider"

private def file_part : CrystalLLM::Transport::Multipart::FilePart
  CrystalLLM::Transport::Multipart::FilePart.new(IO::Memory.new("wav"), "audio/wav", "ruby.wav")
end

private def render(model : String?, *, language : CrystalLLM::Transcription::Language? = nil,
                   speaker_names : Array(String)? = nil,
                   provider_options = XAISpec::Payload.new, part = file_part) : CrystalLLM::Transport::Multipart::Form
  XAISpec.responses.render_transcription_payload(part, model: model, language: language,
    speaker_names: speaker_names, provider_options: provider_options).as(CrystalLLM::Transport::Multipart::Form)
end

describe CrystalLLM::Providers::XAI::Transcription do
  it "sends the real model id for the grok-stt routing name, before the file" do
    XAISpec.with_server(FakeLLM.json(%({"text": "Ruby"}))) do |provider, requests|
      provider.transcribe(IO::Memory.new("RIFF audio"), model: XAISpec.model("grok-stt"), language: nil)

      body = requests.first.body
      requests.first.resource.should eq("/v1/stt")
      body.scan(/(?<!file)name="([^"]+)"/).map(&.[1]).should eq(%w[model file])
      body.should contain("\r\n\r\ngrok-voice-transcribe-2.0\r\n")
    end
  end

  it "counts the reported duration as billed audio seconds" do
    response = OpenAISpec.response(JSON.parse(%({"text": "Ruby", "duration": 3.2, "language": "en",
      "words": [{"text": "Ruby", "start": 0.0, "end": 0.4}]})))

    transcription = XAISpec.responses.parse_transcription_response(response, model: "grok-voice-transcribe-2.0")

    transcription.tokens.audio_seconds.should eq(3.2)
    transcription.duration.should eq(3.2)
    transcription.language.should eq("en")
    transcription.words.not_nil!.size.should eq(1)
  end

  it "sends any other model as given" do
    part = file_part
    payload = render("grok-voice-transcribe-3.0", part: part)

    payload.should eq({"model" => "grok-voice-transcribe-3.0", "file" => part})
  end

  it "lets a String option replace the model and keeps the file last" do
    part = file_part
    payload = render("grok-stt", part: part,
      provider_options: XAISpec.json(%({"file": "x", "model": "other", "keyterm": "Ruby"})))

    payload.keys.should eq(%w[model keyterm file])
    payload["model"].should eq("other")
    payload["keyterm"].should eq("Ruby")
    payload["file"].as(CrystalLLM::Transport::Multipart::FilePart).should be(part)
  end

  it "turns on diarization for empty speaker_names" do
    payload = render("grok-stt", language: "en", speaker_names: [] of String)

    payload["language"].should eq("en")
    payload["diarize"].should eq(true)
  end

  it "takes word timestamps only, and rejects what the endpoint does not read" do
    protocol = XAISpec.responses

    protocol.render_transcription_options(timestamps: nil).should be_empty
    protocol.render_transcription_options(timestamps: :word).should be_empty
    expect_raises(ArgumentError, "xAI transcription timestamps must be word") do
      protocol.render_transcription_options(timestamps: :segment)
    end
    protocol.rejected_options("transcribe").should eq(%w[format temperature prompt speaker_references named_speakers])
    protocol.transcription_url.should eq("stt")
  end
end
