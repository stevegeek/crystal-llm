# ported from spec/ruby_llm/protocols/vertexai/text_to_speech_spec.rb @ ruby_llm 2.2.3.
# Cloud Text-to-Speech is a local server, reached through
# `VertexSpec.redirect`; the live examples are not ported.

require "../../spec_helper"
require "../../support/vertexai_provider"

private MODEL = "Chirp3-HD"
private AUDIO = "ID3\u0004audio"

private class TextToSpeechSpecOwner
  include CrystalLLM::Accounting::Usage::Owner
end

private def synthesized : String
  {audioContent: Base64.strict_encode(AUDIO)}.to_json
end

# Runs the block with a Context in *location* whose Cloud Text-to-Speech
# requests go to a local server answering with *status* and *body*, the
# instrumenter that saw its events, and the requests it received.
private def with_speech(body : String = synthesized, status : Int32 = 200, location : String = "eu",
                        & : CrystalLLM::Context, CaptureInstrumenter, Array(TransportSpec::Request), String ->) : Nil
  handler = ->(context : HTTP::Server::Context, _request : TransportSpec::Request) do
    VertexSpec.reply(context, body, status)
  end
  VertexSpec.with_base(handler) do |base, requests|
    host = location == "global" ? "texttospeech.googleapis.com" : "#{location}-texttospeech.googleapis.com"
    VertexSpec.hosts["https://#{host}"] = "#{base}/#{location}-tts"
    vertex = VertexSpec.config(base, location)
    instrumenter = CaptureInstrumenter.new
    context = CrystalLLM.context do |config|
      config.vertexai_project_id = "speech-project"
      config.vertexai_location = location
      config.vertexai_service_account_key = vertex.vertexai_service_account_key
      config.instrumenter = instrumenter
      config.max_retries = 0
    end
    yield context, instrumenter, requests, base
  end
end

private def speak(context : CrystalLLM::Context, input : String = "Ruby is a programming language.",
                  **options) : CrystalLLM::Speech
  context.speak(input, **options, model: MODEL, provider: :vertexai, assume_model_exists: true)
end

private def usage_events(instrumenter : CaptureInstrumenter) : Array(CrystalLLM::Support::Instrumentation::Payload)
  instrumenter.events.compact_map { |(name, payload)| payload if name == "usage.crystal_llm" }
end

private def options(text : String) : CrystalLLM::Protocol::Payload
  JSON.parse(text).as_h
end

describe CrystalLLM::Protocols::VertexAI::TextToSpeech do
  it "synthesizes at the endpoint of the configured location with the default voice" do
    with_speech do |context, _, requests|
      speech = speak(context)

      requests.size.should eq(1)
      VertexSpec.path(requests.first).should eq("/eu-tts/v1/text:synthesize")
      requests.first.headers["Authorization"].should eq("Bearer test-token")
      requests.first.headers["X-Goog-User-Project"].should eq("speech-project")
      VertexSpec.body(requests.first).should eq(JSON.parse(%({
        "input": {"text": "Ruby is a programming language."},
        "voice": {"languageCode": "en-US", "name": "en-US-Chirp3-HD-Charon"},
        "audioConfig": {"audioEncoding": "MP3"}
      })))
      String.new(speech.data).should eq(AUDIO)
      speech.model.should eq(MODEL)
      speech.voice.should eq("en-US-Chirp3-HD-Charon")
      speech.format.should eq("mp3")
      speech.mime_type.should eq("audio/mpeg")
    end
  end

  it "records and prices the characters sent for the owner, since Google bills characters, not tokens" do
    with_speech do |context, instrumenter|
      owner = TextToSpeechSpecOwner.new
      speech = CrystalLLM.with_owner(owner) { speak(context, "Grüße aus\nKöln!") }

      speech.tokens.characters.should eq(15)
      speech.tokens.input.should be_nil
      speech.cost.total.not_nil!.should be_close(0.00045, 1e-12)
      events = usage_events(instrumenter)
      events.size.should eq(1)
      event = events.first
      {event["operation"], event["provider"], event["model"], event["status"]}
        .should eq({"speech", "vertexai", MODEL, "succeeded"})
      event["owner"].should eq(owner)
      event["tokens"].as(CrystalLLM::Tokens).characters.should eq(15)
      event["cost"].as(CrystalLLM::Cost).total.not_nil!.should be_close(0.00045, 1e-12)
    end
  end

  it "takes a voice in any language and the encodings by either name" do
    {"wav" => "LINEAR16", "LINEAR16" => "LINEAR16", "opus" => "OGG_OPUS", "OGG_OPUS" => "OGG_OPUS",
     "mulaw" => "MULAW", "alaw" => "ALAW"}.each do |format, encoding|
      with_speech do |context, _, requests|
        speech = speak(context, "Hallo", voice: "de-DE-Chirp3-HD-Leda", format: format)

        body = VertexSpec.body(requests.first)
        body["voice"].should eq(JSON.parse(%({"languageCode": "de-DE", "name": "de-DE-Chirp3-HD-Leda"})))
        body["audioConfig"].should eq(JSON.parse(%({"audioEncoding": "#{encoding}"})))
        speech.format.should eq(CrystalLLM::Protocols::VertexAI::TextToSpeech::ENCODINGS.key_for(encoding))
      end
    end
  end

  it "names a bare voice in American English and reports the audio type of each container" do
    with_speech do |context|
      speech = speak(context, "Hi", voice: "Aoede", format: "opus")
      speech.voice.should eq("en-US-Chirp3-HD-Aoede")
      speech.mime_type.should eq("audio/ogg")
      speak(context, "Hi", format: "wav").mime_type.should eq("audio/wav")
      speak(context, "Hi", format: "mulaw").mime_type.should eq("audio/wav")
    end
  end

  it "passes an encoding it has no name for through, as the format in lower case" do
    with_speech do |context, _, requests|
      speech = speak(context, "Hi", format: "PCM")

      VertexSpec.body(requests.first)["audioConfig"]["audioEncoding"].should eq("PCM")
      speech.format.should eq("pcm")
      speech.mime_type.should eq("audio/pcm")
    end
  end

  it "merges provider options into the request" do
    with_speech do |context, _, requests|
      speak(context, "Hi", provider_options: options(%({"audioConfig": {"speakingRate": 1.2},
                                                         "input": {"customPronunciations": {"pronunciations": []}}})))

      VertexSpec.body(requests.first).should eq(JSON.parse(%({
        "input": {"text": "Hi", "customPronunciations": {"pronunciations": []}},
        "voice": {"languageCode": "en-US", "name": "en-US-Chirp3-HD-Charon"},
        "audioConfig": {"audioEncoding": "MP3", "speakingRate": 1.2}
      })))
    end
  end

  {
    "text"                         => %({"input": {"ssml": "<speak>Other text</speak>"}}),
    "voice"                        => %({"voice": {"languageCode": "en-GB"}}),
    "voice in its proto spelling"  => %({"voice": {"language_code": "de-DE"}}),
    "custom voice"                 => %({"voice": {"customVoice": {"model": "projects/p/locations/eu/models/m"}}}),
    "format"                       => %({"audioConfig": {"audioEncoding": "LINEAR16"}}),
    "format in its proto spelling" => %({"audio_config": {"audio_encoding": "LINEAR16"}}),
  }.each do |argument, given|
    it "refuses provider options that set the #{argument}" do
      with_speech do |context, _, requests|
        expect_raises(ArgumentError, /instead of provider_options/) do
          speak(context, "Hi", provider_options: options(given))
        end
        requests.should be_empty
      end
    end
  end

  {"global" => "global-tts", "us" => "us-tts", "europe-west4" => "europe-west4-tts"}.each do |configured, prefix|
    it "uses the endpoint of vertexai_location #{configured}" do
      with_speech(location: configured) do |context, _, requests|
        speak(context)

        VertexSpec.path(requests.first).should eq("/#{prefix}/v1/text:synthesize")
      end
    end
  end

  it "builds the Cloud Text-to-Speech host from the location" do
    {"global" => "texttospeech.googleapis.com", "us" => "us-texttospeech.googleapis.com",
     "europe-west4" => "europe-west4-texttospeech.googleapis.com"}.each do |location, host|
      config = CrystalLLM::Configuration.new
      config.vertexai_project_id = "speech-project"
      config.vertexai_location = location
      connection = CrystalLLM::Providers::VertexAI.new(config).text_to_speech_connection.connection
      connection.url_prefix.to_s.should eq("https://#{host}/v1")
    end
  end

  it "ignores a custom Vertex AI api base, which serves a different service" do
    with_speech do |context, _, requests|
      context.config.vertexai_api_base = "https://aiplatform.eu.rep.googleapis.com/v1beta1"

      speak(context)

      VertexSpec.path(requests.first).should eq("/eu-tts/v1/text:synthesize")
    end
  end

  it "keeps Gemini speech models on the Gemini protocol" do
    config = CrystalLLM::Configuration.new
    config.vertexai_project_id = "speech-project"
    config.vertexai_location = "eu"
    provider = CrystalLLM::Providers::VertexAI.new(config)
    model = CrystalLLM::Model.default("gemini-2.5-flash-tts", "vertexai")

    provider.protocol_for(model, CrystalLLM::Provider::Request.new(operation: "speak"))
      .should_not eq(CrystalLLM::Protocols::VertexAI::TextToSpeech)
  end

  {
    {400, "INVALID_ARGUMENT", "Voice does not exist"}                          => CrystalLLM::BadRequestError,
    {401, "UNAUTHENTICATED", "Request had invalid authentication credentials"} => CrystalLLM::UnauthorizedError,
    {403, "PERMISSION_DENIED", "Cloud Text-to-Speech API has not been used in project 123 before or it is " \
                               "disabled"} => CrystalLLM::ForbiddenError,
    {429, "RESOURCE_EXHAUSTED", "Quota exceeded for quota metric"} => CrystalLLM::RateLimitError,
    {500, "INTERNAL", "Internal error"}                            => CrystalLLM::ServerError,
    {503, "UNAVAILABLE", "The service is currently unavailable"}   => CrystalLLM::ServiceUnavailableError,
  }.each do |(status, code, message), error_class|
    it "raises #{error_class} for a #{status} #{code}" do
      body = {error: {code: status, message: message, status: code}}.to_json
      with_speech(body, status) do |context, instrumenter|
        error = expect_raises(CrystalLLM::Error) { speak(context) }

        error.class.should eq(error_class)
        error.message.to_s.should contain(message.split.first)
        usage_events(instrumenter).map(&.["status"]).should eq(["failed"])
      end
    end
  end

  it "records a refused request as unbilled" do
    with_speech({error: {code: 400, message: "Bad voice"}}.to_json, 400) do |context, instrumenter|
      expect_raises(CrystalLLM::BadRequestError) { speak(context) }

      usage_events(instrumenter).first["tokens"].as(CrystalLLM::Tokens).input.should eq(0)
    end
  end

  it "raises when the response carries no audio" do
    with_speech("{}") do |context|
      expect_raises(CrystalLLM::Error, /returned no audio/) { speak(context) }
    end
  end

  it "refuses to stream, which the REST API cannot do" do
    with_speech do |context, _, requests|
      expect_raises(CrystalLLM::Error, /doesn't support streaming speech/) do
        context.speak("Hi", model: MODEL, provider: :vertexai, assume_model_exists: true) { }
      end
      requests.should be_empty
    end
  end
end
