# ported from spec/ruby_llm/protocols/gemini/file_transcription_spec.rb @ ruby_llm 2.3.0.
# The requests go through a local server.

require "../interactions_helper"
require "../../../src/crystal_llm/providers/gemini"
require "../../support/vertexai_provider"

private def j(text : String) : JSON::Any
  InteractionsSpec.json(text)
end

private MODEL = InteractionsSpec::TRANSCRIPTION_MODEL

private ANSWER = %({"status": "completed", "steps": [{"type": "model_output", "content": [
  {"type": "text", "text": "Hello there", "annotations": [
    {"type": "word_info", "text": "Hello", "speaker": "spk:0", "start_offset": "0s", "end_offset": "0.500s"},
    {"type": "word_info", "text": "there", "speaker": "spk:0", "start_offset": "0.500s", "end_offset": "1.250s"}
  ]}
]}], "usage": {"total_input_tokens": 14, "total_output_tokens": 0}})

private def interactions(provider = InteractionsSpec.provider) : InteractionsSpec::Protocol
  InteractionsSpec.protocol(provider, InteractionsSpec.model(MODEL))
end

private def render(attachment : CrystalLLM::Attachment, *, language : CrystalLLM::Transcription::Language? = nil,
                   speaker_names : Array(String)? = nil, prompt : String? = nil,
                   provider_options : CrystalLLM::Protocol::Payload = CrystalLLM::Protocol::Payload.new) : JSON::Any
  JSON::Any.new(interactions.render_transcription_payload(attachment, model: MODEL, language: language,
    speaker_names: speaker_names, prompt: prompt, provider_options: provider_options))
end

private VERTEX_MODEL = "gemini-3.5-transcribe-preview"

private def vertex(location : String = "global") : CrystalLLM::Providers::VertexAI
  config = CrystalLLM::Configuration.new
  config.vertexai_project_id = "test-project"
  config.vertexai_location = location
  CrystalLLM::Providers::VertexAI.new(config)
end

private def transcription(provider = vertex) : CrystalLLM::Providers::VertexAI::Transcription
  CrystalLLM::Providers::VertexAI::Transcription.new(provider)
end

private def vertex_model(id : String = VERTEX_MODEL) : CrystalLLM::Model
  CrystalLLM::Model.build(id: id, name: id, provider: "vertexai")
end

describe CrystalLLM::Protocols::Gemini::FileTranscription do
  it "routes only dedicated transcription models to their dedicated protocols" do
    config = InteractionsSpec.config
    config.gemini_api_key = "test"
    gemini = CrystalLLM::Providers::Gemini.new(config)
    transcribe = CrystalLLM::Provider::Request.new(operation: "transcribe")
    default = gemini.protocols["gemini"]

    gemini.protocol_for(InteractionsSpec.model(MODEL), transcribe).should eq(CrystalLLM::Protocols::Interactions)
    gemini.protocol_for(InteractionsSpec.model, transcribe).should eq(default)
    gemini.protocol_for(InteractionsSpec.model(MODEL), CrystalLLM::Provider::Request.new).should eq(default)
    vertex.protocol_for(vertex_model, transcribe).should eq(CrystalLLM::Providers::VertexAI::Transcription)
    vertex.protocol_for(vertex_model("gemini-2.5-flash"), transcribe).should eq(vertex.protocols["gemini"])
  end

  it "renders Interactions verbatim metadata in mode and preserves inline audio bytes" do
    attachment = InteractionsSpec.wav
    options = interactions.render_transcription_options(timestamps: :word)

    payload = render(attachment, language: "en-US", speaker_names: ["Speaker"], provider_options: options)

    payload["generation_config"].should eq(j(%({"transcription_config": {
      "language_codes": ["en-US"],
      "mode": {"type": "verbatim", "diarization_mode": "speaker", "timestamp_granularities": ["word"]}
    }})))
    payload["model"].should eq(MODEL)
    payload["store"].should eq(false)
    payload["input"][0]["type"].should eq("audio")
    payload["input"][0]["mime_type"].should eq("audio/wav")
    Base64.decode_string(payload["input"][0]["data"].as_s).should eq(attachment.content)
  end

  it "preserves Interactions speaker-only annotations without fabricating timing" do
    response = InteractionsSpec.response(j(%({"status": "completed", "steps": [{"type": "model_output", "content": [
      {"type": "text", "text": "Hello", "annotations": [{"type": "word_info", "text": "Hello", "speaker": "spk:0"}]}
    ]}], "usage": {"total_input_tokens": 14, "total_output_tokens": 0}})))

    result = interactions.parse_transcription_response(response, model: MODEL)

    result.text.should eq("Hello")
    result.model.should eq(MODEL)
    result.words.not_nil!.map(&.to_h).should eq([j(%({"word": "Hello", "speaker": "spk:0"})).as_h])
    result.tokens.input.should eq(14)
    result.tokens.output.should eq(0)
    result.duration.should be_nil
  end

  it "reads word offsets as seconds, and no words when the answer has none" do
    words = interactions.parse_transcription_response(InteractionsSpec.response(j(ANSWER)), model: MODEL).words

    words.not_nil!.map(&.to_h).should eq([
      j(%({"word": "Hello", "speaker": "spk:0", "start": 0.0, "end": 0.5})).as_h,
      j(%({"word": "there", "speaker": "spk:0", "start": 0.5, "end": 1.25})).as_h,
    ])
    plain = InteractionsSpec.response(j(%({"status": "completed", "steps": [{"type": "model_output", "content": [
      {"type": "text", "text": "Hello"}]}]})))
    interactions.parse_transcription_response(plain, model: MODEL).words.should be_nil
  end

  it "leaves combining custom vocabulary with diarization to Gemini" do
    payload = render(InteractionsSpec.wav, speaker_names: ["Alice"], prompt: "RubyLLM")

    payload["generation_config"]["transcription_config"].should eq(j(%({
      "custom_vocabulary": ["RubyLLM"], "mode": {"type": "verbatim", "diarization_mode": "speaker"}
    })))
  end

  it "rejects unknown granularities and unsupported reference clips instead of ignoring them" do
    interactions.render_transcription_options(timestamps: nil).should be_empty
    expect_raises(ArgumentError, /must be word/) { interactions.render_transcription_options(timestamps: :segment) }
    expect_raises(ArgumentError, /must be word/) { interactions.render_transcription_options(timestamps: ["word"]) }
    expect_raises(ArgumentError, /speaker references/) do
      InteractionsSpec.provider.transcribe(InteractionsSpec.wav, model: InteractionsSpec.model(MODEL),
        language: nil, speaker_references: [InteractionsSpec.wav])
    end
    expect_raises(ArgumentError, /format, speaker references, or temperature/) do
      interactions.transcribe(InteractionsSpec.wav, model: MODEL, language: nil, format: "srt")
    end
    expect_raises(ArgumentError, /format, speaker references, or temperature/) do
      interactions.transcribe(InteractionsSpec.wav, model: MODEL, language: nil, temperature: 0.2)
    end
  end

  it "takes exactly one audio file" do
    expect_raises(ArgumentError, "Dedicated transcription requires exactly one audio file") do
      interactions.transcribe(InteractionsSpec.png, model: MODEL, language: nil)
    end
  end

  it "neither streams nor names speakers" do
    interactions.rejected_options("transcribe").should eq(["named_speakers"])
    interactions.rejected_options("paint").should be_empty
    render(InteractionsSpec.wav, speaker_names: [] of String)["generation_config"]["transcription_config"]["mode"]
      .should eq(j(%({"type": "verbatim", "diarization_mode": "speaker"})))
    expect_raises(CrystalLLM::Error, /doesn't support streaming transcription/) do
      interactions.transcribe(InteractionsSpec.wav, model: MODEL, language: nil,
        on_chunk: ->(_chunk : CrystalLLM::TranscriptionChunk) { nil })
    end
    expect_raises(ArgumentError, /does not accept named_speakers/) do
      InteractionsSpec.provider.transcribe(InteractionsSpec.wav, model: InteractionsSpec.model(MODEL),
        language: nil, speaker_names: ["Alice"])
    end
  end

  it "transcribes through the interactions endpoint and accounts for the usage" do
    InteractionsSpec.with_server(ANSWER) do |base, requests|
      audio = InteractionsSpec.wav

      result = InteractionsSpec.provider(base).transcribe(audio, model: InteractionsSpec.model(MODEL),
        language: "en-US", timestamps: :word, prompt: "RubyLLM")

      result.text.should eq("Hello there")
      result.words.not_nil!.map(&.text).should eq(%w[Hello there])
      result.tokens.input.should eq(14)
      result.crystal_llm_usage_entries.map(&.operation).should eq(["transcription"])
      requests.map { |request| {request.method, request.resource} }.should eq([{"POST", "/v1beta/interactions"}])
      requests.first.headers["x-goog-api-key"].should eq("test-key")
      j(requests.first.body).should eq(j({
        model: MODEL, store: false,
        input: [{type: "audio", mime_type: "audio/wav", data: audio.encoded}],
        generation_config: {transcription_config: {
          language_codes: ["en-US"], custom_vocabulary: ["RubyLLM"],
          mode: {type: "verbatim", timestamp_granularities: ["word"]},
        }},
      }.to_json))
    end
  end

  it "renders candidate languages for both APIs" do
    payload = render(InteractionsSpec.wav, language: %w[en-US it-IT])
    payload["generation_config"]["transcription_config"]["language_codes"].should eq(j(%(["en-US", "it-IT"])))

    payload = JSON::Any.new(transcription.render_transcription_payload(InteractionsSpec.wav, model: VERTEX_MODEL,
      language: %w[en-US it-IT], speaker_names: nil, prompt: nil, provider_options: CrystalLLM::Protocol::Payload.new))
    payload["generationConfig"]["audioTranscriptionConfig"]["languageCodes"].should eq(j(%(["en-US", "it-IT"])))
  end

  it "renders Vertex transcription configuration without a generated text prompt" do
    options = transcription.render_transcription_options(timestamps: :word)
    payload = JSON::Any.new(transcription.render_transcription_payload(InteractionsSpec.wav, model: VERTEX_MODEL,
      language: "en-US", speaker_names: ["Speaker"], prompt: nil, provider_options: options))

    payload["generationConfig"].should eq(j(%({"audioTranscriptionConfig": {
      "languageCodes": ["en-US"], "diarization": true, "wordTimestamp": true
    }})))
    payload["contents"][0]["parts"].as_a.size.should eq(1)
    payload["contents"][0]["parts"][0].as_h.has_key?("inline_data").should be_true
    expect_raises(ArgumentError, /must be word/) { transcription.render_transcription_options(timestamps: :segment) }
    transcription.render_transcription_options(timestamps: nil).should be_empty
  end

  it "joins Vertex text once and preserves separate speakers with numeric word offsets" do
    parts = %([{"text": "Hello. ", "audioTranscription": {
      "text": "Hello. ", "speakerLabel": "spk:0",
      "words": [{"word": "Hello.", "startOffset": "0s", "endOffset": "0.500s"}]
    }}, {"audioTranscription": {"text": "Hi.", "speakerLabel": "spk:1"}}])
    response = InteractionsSpec.response(j(%({"candidates": [{"content": {"parts": #{parts}}}]})))

    result = transcription.parse_transcription_response(response, model: VERTEX_MODEL)

    result.text.should eq("Hello. Hi.")
    result.segments.not_nil!.map(&.to_h["speaker"]).should eq(["spk:0", "spk:1"])
    result.words.not_nil!.map(&.to_h).should eq([j(%({"word": "Hello.", "speaker": "spk:0", "start": 0.0, "end": 0.5})).as_h])
    result.tokens.input.should be_nil
  end

  it "raises with the block reason when Vertex blocks a dedicated transcription" do
    blocked = j(%({"promptFeedback": {"blockReason": "PROHIBITED_CONTENT"},
                   "usageMetadata": {"promptTokenCount": 119, "totalTokenCount": 119}, "modelVersion": "#{VERTEX_MODEL}"}))
    silent = j(%({"candidates": [{"content": {"role": "model", "parts": []}, "finishReason": "STOP"}],
                  "usageMetadata": {"promptTokenCount": 119, "totalTokenCount": 119}, "modelVersion": "#{VERTEX_MODEL}"}))

    expect_raises(CrystalLLM::ContentFilterError, "Gemini blocked the transcription: PROHIBITED_CONTENT") do
      transcription.parse_transcription_response(InteractionsSpec.response(blocked), model: VERTEX_MODEL)
    end
    transcription.parse_transcription_response(InteractionsSpec.response(silent), model: VERTEX_MODEL).text.should eq("")
  end

  it "rejects unsupported reference clips through Vertex AI instead of ignoring them" do
    expect_raises(ArgumentError, /speaker references/) do
      vertex.transcribe(InteractionsSpec.wav, model: vertex_model, language: nil, speaker_references: [InteractionsSpec.wav])
    end
  end

  it "rejects non-global Vertex dedicated models before the request" do
    expect_raises(ArgumentError, /requires vertexai_location/) do
      vertex("us-central1").transcribe(InteractionsSpec.wav, model: vertex_model, language: nil)
    end
  end

  it "rejects non-global Vertex Live models before the connection" do
    live = CrystalLLM::Providers::VertexAI::LiveTranscription.new(vertex("us-central1"))
    expect_raises(ArgumentError, /Live transcription requires vertexai_location/) do
      live.validate_transcription_request(format: nil, speaker_names: nil, speaker_references: nil, temperature: nil)
    end
    vertex.protocol_for(vertex_model("gemini-3.5-transcribe-live-preview"),
      CrystalLLM::Provider::Request.new(operation: "transcribe")).should eq(CrystalLLM::Providers::VertexAI::LiveTranscription)
  end

  it "transcribes through Vertex AI generateContent" do
    handler = ->(context : HTTP::Server::Context, _request : TransportSpec::Request) do
      VertexSpec.reply(context, {candidates:    [{content: {parts: [{text: "Hello there"}]}}],
                                 usageMetadata: {promptTokenCount: 14, candidatesTokenCount: 3}})
    end
    VertexSpec.with_server(handler, "global") do |provider, requests|
      result = provider.transcribe(InteractionsSpec.wav, model: vertex_model, language: "en-US", timestamps: :word)

      result.text.should eq("Hello there")
      result.tokens.input.should eq(14)
      VertexSpec.path(requests.first)
        .should eq("/v1beta1/projects/test-project/locations/global/publishers/google/models/#{VERTEX_MODEL}:generateContent")
      j(requests.first.body)["generationConfig"]
        .should eq(j(%({"audioTranscriptionConfig": {"languageCodes": ["en-US"], "wordTimestamp": true}})))
    end
  end
end
