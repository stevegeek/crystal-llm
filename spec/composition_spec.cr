# ported from spec/ruby_llm/composition_spec.rb @ ruby_llm 2.3.0
#
# The live examples replay their cassettes against a local server. Where
# ruby_llm doubles the provider and its resolution, a fake provider notes
# the arguments it was called with.
# Not ported: "rejects unknown keyword arguments", which the compiler does.
require "./spec_helper"
require "./support/live_cassette"
require "./support/vertexai_provider"

private JINGLE = "A short cheerful ukulele jingle, instrumental only."
private AUDIO  = "audio bytes"

private class CompositionSpecOwner
  include CrystalLLM::Accounting::Usage::Owner
end

# A provider that composes AUDIO, and notes what it was asked for.
private class Composer < CrystalLLM::Provider
  record Call, prompt : String, model : String?, duration : Float64?, format : String?, attachments : Int32,
    provider_options : CrystalLLM::Protocol::Payload

  class_getter calls = [] of Call

  def api_base : String
    "http://127.0.0.1:9"
  end

  def headers : Hash(String, String)
    {} of String => String
  end

  def compose(prompt : String, *, model : CrystalLLM::Model?, duration : Float64? = nil, format : String? = nil,
              with sources = nil,
              provider_options : CrystalLLM::Protocol::Payload = CrystalLLM::Protocol::Payload.new,
              on_chunk : Proc(CrystalLLM::CompositionChunk, Nil)? = nil) : CrystalLLM::Composition
    Composer.calls << Call.new(prompt, model.try(&.id), duration, format,
      CrystalLLM::Attachment.wrap(sources, config: config).size, provider_options)
    CrystalLLM::Composition.new(data: AUDIO, model: model.try(&.id))
  end
end

# Registers the composer in Gemini's place, the provider of the default
# composition model.
private def with_composer(& : -> Nil) : Nil
  Composer.calls.clear
  CrystalLLM::Provider.register(:gemini, Composer)
  begin
    yield
  ensure
    CrystalLLM::Provider.register(:gemini, CrystalLLM::Providers::Gemini)
  end
end

private def model_info(id : String = "music_v1") : CrystalLLM::Model
  CrystalLLM::Model.build(id: id, name: id, provider: "elevenlabs",
    pricing: json_hash(%({"audio_seconds": {"standard": {"input_per_million": 2500}}})))
end

private def usage_event(instrumenter : CaptureInstrumenter)
  instrumenter.events.find! { |(name, _)| name == "usage.crystal_llm" }[1]
end

describe CrystalLLM::Composition do
  describe "basic functionality" do
    it "composes a clip with Gemini" do
      LiveCassette.with("composition_basic_functionality_composes_a_clip_with_gemini", "gemini") do |context|
        clip = context.compose(JINGLE, model: "lyria-3-clip-preview", provider: :gemini, assume_model_exists: true)

        clip.data.size.should be > 1000
        clip.model.should eq("lyria-3-clip-preview")
        clip.format.should eq("mp3")
        clip.mime_type.should eq("audio/mpeg")
        clip.text.should be_a(String)
        clip.tokens.output.not_nil!.should be > 0
      end
    end

    it "composes a clip on Vertex AI" do
      StubServer.run do |stubs|
        CrystalLLM::Provider.register(:vertexai, CrystalLLM::Providers::VertexAI)
        LiveCassette.stubs("composition_basic_functionality_composes_a_clip_on_vertex_ai", stubs,
          {"<GOOGLE_CLOUD_PROJECT>" => "test-project", "<GOOGLE_CLOUD_LOCATION>" => "us-central1"})
        context = CrystalLLM::Context.new(VertexSpec.config(stubs.base))

        clip = context.compose(JINGLE, model: "lyria-3-clip-preview", provider: :vertexai, assume_model_exists: true)

        clip.data.size.should be > 1000
        clip.mime_type.should eq("audio/mpeg")
        clip.text.should be_a(String)
      end
    end

    it "composes a sound effect of the requested length with ElevenLabs" do
      cassette = "composition_basic_functionality_composes_a_sound_effect_of_the_requested_length_with_elevenlabs"
      LiveCassette.with(cassette, "elevenlabs") do |context|
        effect = context.compose("A wooden door creaking open", model: "eleven_text_to_sound_v2",
          provider: :elevenlabs, assume_model_exists: true, duration: 2)

        effect.data.size.should be > 1000
        effect.format.should eq("mp3")
        effect.duration.should eq(2)
        effect.tokens.audio_seconds.should eq(2)
      end
    end
  end

  describe ".compose" do
    it "uses the configured default composition model" do
      with_composer do
        composition = CrystalLLM.compose("A lo-fi beat")

        composition.to_blob.should eq(AUDIO.to_slice)
        Composer.calls.should eq([Composer::Call.new("A lo-fi beat", "lyria-3.5", nil, nil, 0,
          CrystalLLM::Protocol::Payload.new)])
      end
    end

    it "works from a context with its own default composition model" do
      with_composer do
        context = CrystalLLM.context { |config| config.default_composition_model = "lyria-3-clip-preview" }

        context.compose("A lo-fi beat", duration: 30, format: "wav")

        Composer.calls.should eq([Composer::Call.new("A lo-fi beat", "lyria-3-clip-preview", 30.0, "wav", 0,
          CrystalLLM::Protocol::Payload.new)])
      end
    end

    it "reports the format and size on the instrumentation event" do
      with_composer do
        instrumenter = CaptureInstrumenter.new
        CrystalLLM.context { |config| config.instrumenter = instrumenter }.compose("A lo-fi beat")

        event = instrumenter.events.find! { |(name, _)| name == "composition.crystal_llm" }[1]
        event["model"].should eq("lyria-3.5")
        event["format"].should eq("mp3")
        event["audio_bytes"].should eq(11)
        event["prompt"].should eq("A lo-fi beat")
      end
    end
  end

  describe "usage" do
    it "reports the seconds it generated to the usage ledger, attributed to its owner" do
      StubServer.with("elevenlabs") do |context, stubs|
        instrumenter = CaptureInstrumenter.new
        context.config.instrumenter = instrumenter
        stubs.on("POST", "/v1/sound-generation", "mp3", content_type: "audio/mpeg")
        owner = CompositionSpecOwner.new

        context.compose("A wooden door creaking open", model: "eleven_text_to_sound_v2", provider: :elevenlabs,
          assume_model_exists: true, duration: 2, owner: owner)

        usage = usage_event(instrumenter)
        usage["operation"].should eq("composition")
        usage["provider"].should eq("elevenlabs")
        usage["model"].should eq("eleven_text_to_sound_v2")
        usage["status"].should eq("succeeded")
        usage["owner"].should eq(owner)
        usage["tokens"].as(CrystalLLM::Tokens).audio_seconds.should eq(2)
      end
    end

    it "prices the seconds at the rate set with config.price" do
      CrystalLLM.config.price("eleven_text_to_sound_v2", provider: :elevenlabs,
        audio_seconds: {standard: {input_per_million: 2_000}})
      StubServer.with("elevenlabs") do |context, stubs|
        stubs.on("POST", "/v1/sound-generation", "mp3", content_type: "audio/mpeg")

        effect = context.compose("Rain on a tin roof", model: "eleven_text_to_sound_v2", provider: :elevenlabs,
          assume_model_exists: true, duration: 10)

        effect.cost.total.not_nil!.should be_close(0.02, 1e-9)
      end
    end
  end

  describe "tracked usage" do
    it "sums the usage and cost of every provider attempt" do
      composition = CrystalLLM::Composition.new(data: AUDIO, model: "music_v1", duration: 30)
      composition.crystal_llm_usage_entries = Array.new(2) do
        CrystalLLM::Accounting::Usage::Entry.new(operation: "composition", provider: "elevenlabs", model: "music_v1",
          status: "succeeded", tokens: CrystalLLM::Tokens.new(audio_seconds: 30),
          cost: CrystalLLM::Cost.new(total: 0.075))
      end

      composition.tokens.audio_seconds.should eq(60)
      composition.cost.total.not_nil!.should be_close(0.15, 1e-9)
    end
  end

  describe "#cost" do
    it "prices the requested seconds at the model price per second" do
      composition = CrystalLLM::Composition.new(data: AUDIO, model: "music_v1", duration: 30)
      composition.model_info = model_info

      composition.cost.total.not_nil!.should be_close(0.075, 1e-9)
    end

    it "leaves the cost unknown when the model chose the length" do
      composition = CrystalLLM::Composition.new(data: AUDIO, model: "music_v1")
      composition.model_info = model_info

      composition.cost.total.should be_nil
    end
  end

  describe "#format" do
    it "names the format of the MIME type the provider returned" do
      {"audio/wav" => "wav", "audio/mpeg" => "mp3", "audio/x-flac" => "flac"}.each do |mime_type, format|
        CrystalLLM::Composition.new(data: "", model: "lyria-3.5", mime_type: mime_type).format.should eq(format)
      end
    end

    it "defaults to MP3" do
      composition = CrystalLLM::Composition.new(data: "", model: "music_v1")

      composition.format.should eq("mp3")
      composition.mime_type.should eq("audio/mpeg")
    end
  end

  describe "#save" do
    it "writes the audio bytes and returns the path" do
      composition = CrystalLLM::Composition.new(data: AUDIO, model: "music_v1")
      path = File.tempname("theme", ".mp3")

      begin
        composition.save(path).should eq(path)
        File.read(path).should eq(AUDIO)
        composition.to_blob.should eq(AUDIO.to_slice)
      ensure
        File.delete?(path)
      end
    end
  end

  describe "#inspect" do
    it "summarizes the audio instead of printing it" do
      composition = CrystalLLM::Composition.new(data: AUDIO, model: "music_v1", duration: 10)

      composition.inspect.should eq(
        %(#<CrystalLLM::Composition model: "music_v1", format: "mp3", duration: 10.0, data: "11 bytes">))
    end
  end
end
