# ported from spec/ruby_llm/protocols/elevenlabs/compositions_spec.rb @ ruby_llm 2.3.0
#
# A duration is a Float64, so a length in seconds is sent as one.
require "../../spec_helper"
require "../../support/stub_server"
require "../elevenlabs_helper"

private MUSIC        = "music_v1"
private SOUND_EFFECT = "eleven_text_to_sound_v2"

private def protocol : CrystalLLM::Protocols::ElevenLabs
  ElevenLabsSpec.protocol
end

private def j(value) : JSON::Any
  JSON.parse(value.to_json)
end

private def rendered(prompt : String, **options) : JSON::Any
  j(protocol.render_composition_payload(prompt, **options))
end

private def audio(stubs : StubServer::Stubs, path : String, body : String = "mp3", *, json = nil) : StubServer::Stub
  stubs.on("POST", path, body, content_type: "audio/mpeg", json: json)
end

private OPTIONS = {provider: :elevenlabs, assume_model_exists: true}

describe CrystalLLM::Protocols::ElevenLabs::Compositions do
  describe "#composition_url" do
    it "sends music to the music endpoint and leaves the format to ElevenLabs" do
      protocol.composition_url(model: MUSIC).should eq("v1/music")
    end

    it "streams music from the stream endpoint" do
      protocol.composition_url(model: MUSIC, streaming: true).should eq("v1/music/stream")
    end

    it "sends sound effects to the sound generation endpoint" do
      protocol.composition_url(model: SOUND_EFFECT).should eq("v1/sound-generation")
    end

    it "maps a format onto an ElevenLabs output format" do
      protocol.composition_url(model: MUSIC, format: "pcm").should eq("v1/music?output_format=pcm_44100")
      protocol.composition_url(model: SOUND_EFFECT, format: "mp3_44100_192")
        .should eq("v1/sound-generation?output_format=mp3_44100_192")
    end
  end

  describe "#render_composition_payload" do
    it "asks for music of the requested length in milliseconds" do
      rendered("A heroic theme", model: MUSIC, duration: 12.5)
        .should eq(j({prompt: "A heroic theme", model_id: MUSIC, music_length_ms: 12_500}))
    end

    it "asks for a sound effect of the requested length in seconds" do
      rendered("A door creaking", model: SOUND_EFFECT, duration: 2.0)
        .should eq(j({text: "A door creaking", model_id: SOUND_EFFECT, duration_seconds: 2.0}))
    end

    it "leaves the length to the model when none is given, and merges provider options" do
      rendered("A heroic theme", model: MUSIC, provider_options: json_hash(%({"force_instrumental": true})))
        .should eq(j({prompt: "A heroic theme", model_id: MUSIC, force_instrumental: true}))
    end

    it "renders the fields of the model that provider options send" do
      rendered("A door creaking", model: MUSIC, duration: 2.0,
        provider_options: json_hash(%({"model_id": "#{SOUND_EFFECT}"})))
        .should eq(j({text: "A door creaking", model_id: SOUND_EFFECT, duration_seconds: 2.0}))
      rendered("A heroic theme", model: SOUND_EFFECT, duration: 2.0,
        provider_options: json_hash(%({"model_id": "#{MUSIC}"})))
        .should eq(j({prompt: "A heroic theme", model_id: MUSIC, music_length_ms: 2000}))
    end
  end

  describe "#parse_composition_response" do
    it "keeps the raw audio and the container that was requested" do
      response = CrystalLLM::Transport::Response.new(status: 200, body: "audio bytes")

      composition = protocol.parse_composition_response(response, model: MUSIC, duration: 10.0, format: "opus")

      composition.data.should eq("audio bytes".to_slice)
      composition.model.should eq(MUSIC)
      composition.duration.should eq(10)
      composition.format.should eq("opus")
    end

    it "reports MP3 when ElevenLabs picked the format" do
      response = CrystalLLM::Transport::Response.new(status: 200, body: "audio bytes")

      protocol.parse_composition_response(response, model: MUSIC).mime_type.should eq("audio/mpeg")
    end
  end

  describe "composing" do
    it "streams music in chunks and still returns the whole recording" do
      StubServer.with("elevenlabs") do |context, stubs|
        audio(stubs, "/v1/music/stream", "mp3 bytes",
          json: {prompt: "A heroic theme", model_id: MUSIC, music_length_ms: 3000})
        chunks = [] of CrystalLLM::CompositionChunk

        composition = context.compose("A heroic theme", **OPTIONS, model: MUSIC, duration: 3) { |chunk| chunks << chunk }

        chunks.join { |chunk| String.new(chunk.data) }.should eq("mp3 bytes")
        chunks.map { |chunk| {chunk.format, chunk.mime_type} }.uniq!.should eq([{"mp3", "audio/mpeg"}])
        composition.data.should eq("mp3 bytes".to_slice)
        composition.duration.should eq(3)
      end
    end

    it "streams the format it asked for" do
      StubServer.with("elevenlabs") do |context, stubs|
        stubs.on("POST", "/v1/music/stream?output_format=pcm_44100", "pcm bytes", content_type: "audio/pcm")
        chunks = [] of CrystalLLM::CompositionChunk

        composition = context.compose("A heroic theme", **OPTIONS, model: MUSIC, format: "pcm") do |chunk|
          chunks << chunk
        end

        chunks.map { |chunk| {chunk.format, chunk.mime_type} }.uniq!.should eq([{"pcm", "audio/pcm"}])
        composition.data.should eq("pcm bytes".to_slice)
        composition.format.should eq("pcm")
      end
    end

    it "refuses to stream a sound effect, which ElevenLabs returns whole" do
      StubServer.with("elevenlabs") do |context|
        expect_raises(CrystalLLM::Error, /doesn't stream sound effects/) do
          context.compose("A door creaking", **OPTIONS, model: SOUND_EFFECT) { }
        end
      end
    end

    it "records the length and model that provider options sent" do
      StubServer.with("elevenlabs") do |context, stubs|
        audio(stubs, "/v1/sound-generation",
          json: {text: "A door creaking", model_id: "eleven_text_to_sound_v3", duration_seconds: 5})

        effect = context.compose("A door creaking", **OPTIONS, model: SOUND_EFFECT, duration: 2,
          provider_options: {"model_id" => "eleven_text_to_sound_v3", "duration_seconds" => 5})

        effect.duration.should eq(5)
        effect.model.should eq("eleven_text_to_sound_v3")
      end
    end

    it "names the model that provider options sent in its usage" do
      StubServer.with("elevenlabs") do |context, stubs|
        instrumenter = CaptureInstrumenter.new
        context.config.instrumenter = instrumenter
        audio(stubs, "/v1/sound-generation")

        context.compose("A door creaking", **OPTIONS, model: SOUND_EFFECT,
          provider_options: {model_id: "eleven_text_to_sound_v3"})

        usage = instrumenter.events.find! { |(name, _)| name == "usage.crystal_llm" }[1]
        usage["model"].should eq("eleven_text_to_sound_v3")
        usage["status"].should eq("succeeded")
      end
    end

    it "lets a NotImplementedError from the block through" do
      StubServer.with("elevenlabs") do |context, stubs|
        audio(stubs, "/v1/music/stream", "mp3 bytes")

        expect_raises(NotImplementedError, "no player yet") do
          context.compose("A heroic theme", **OPTIONS, model: MUSIC) { raise NotImplementedError.new("no player yet") }
        end
      end
    end

    it "records a music length set through provider options in seconds" do
      StubServer.with("elevenlabs") do |context, stubs|
        audio(stubs, "/v1/music")

        song = context.compose("A heroic theme", **OPTIONS, model: MUSIC, duration: 3,
          provider_options: {music_length_ms: 15_500})

        song.duration.should eq(15.5)
      end
    end

    it "leaves the length unknown when provider options hand it to the model" do
      StubServer.with("elevenlabs") do |context, stubs|
        audio(stubs, "/v1/music", json: {prompt: "A heroic theme", model_id: MUSIC, music_length_ms: nil})

        song = context.compose("A heroic theme", **OPTIONS, model: MUSIC, duration: 3,
          provider_options: {music_length_ms: nil})

        song.duration.should be_nil
      end
    end

    it "keeps the attempt billed when the block fails after audio arrived" do
      StubServer.with("elevenlabs") do |context, stubs|
        instrumenter = CaptureInstrumenter.new
        context.config.instrumenter = instrumenter
        audio(stubs, "/v1/music/stream", "mp3 bytes")
        failure = CrystalLLM::ServerError.new("boom",
          response: CrystalLLM::Transport::Response.new(status: 500, body: ""))

        error = expect_raises(CrystalLLM::ServerError, "boom") do
          context.compose("A heroic theme", **OPTIONS, model: MUSIC, duration: 3) { raise failure }
        end

        error.should be(failure)
        usage = instrumenter.events.find! { |(name, _)| name == "usage.crystal_llm" }[1]
        usage["status"].should eq("failed")
        usage["tokens"]?.as(CrystalLLM::Tokens?).try(&.input).should be_nil
      end
    end

    it "leaves a bare reference stream unread when it refuses it" do
      StubServer.with("elevenlabs") do |context|
        io = IO::Memory.new("line one\nline two\n")

        expect_raises(ArgumentError, /does not accept with/) do
          context.compose("A heroic theme", **OPTIONS, model: MUSIC, with: io)
        end
        io.pos.should eq(0)
      end
    end

    it "refuses reference media, which the API cannot carry" do
      StubServer.with("elevenlabs") do |context|
        expect_raises(ArgumentError, /does not accept with/) do
          context.compose("A heroic theme", **OPTIONS, model: MUSIC,
            with: File.expand_path("../../fixtures/ruby.wav", __DIR__))
        end
      end
    end
  end
end
