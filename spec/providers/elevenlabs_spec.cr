# ported from spec/ruby_llm/providers/elevenlabs_spec.rb @ ruby_llm 2.2.3. Requests
# go to a local server; the live examples are not ported.

require "../protocols/elevenlabs_helper"

describe CrystalLLM::Providers::ElevenLabs do
  describe "#api_base" do
    it "talks to the ElevenLabs API" do
      ElevenLabsSpec.provider.api_base.should eq("https://api.elevenlabs.io")
    end

    it "honors a configured base" do
      ElevenLabsSpec.provider(ElevenLabsSpec.config("https://api.eu.residency.elevenlabs.io")).api_base
        .should eq("https://api.eu.residency.elevenlabs.io")
    end

    it "refuses a base that already names an endpoint" do
      expect_raises(CrystalLLM::ConfigurationError, /without \/v1\/speech-to-text/) do
        ElevenLabsSpec.provider(ElevenLabsSpec.config("https://api.elevenlabs.io/v1/speech-to-text")).api_base
      end
      expect_raises(CrystalLLM::ConfigurationError, /without \/v1\/text-to-speech\/abc/) do
        ElevenLabsSpec.provider(ElevenLabsSpec.config("https://api.elevenlabs.io/v1/text-to-speech/abc")).api_base
      end
    end
  end

  describe "#headers" do
    it "authenticates with the xi-api-key header" do
      ElevenLabsSpec.provider.headers.should eq({"xi-api-key" => "elevenlabs-key"})
    end
  end

  describe "registration" do
    it "registers the audio, Image & Video, asset, and voice protocols and its options" do
      CrystalLLM::Providers::ElevenLabs.protocols.should eq({
        "elevenlabs" => CrystalLLM::Protocols::ElevenLabs.as(CrystalLLM::Protocol.class),
        "flows"      => CrystalLLM::Protocols::ElevenLabs::Flows.as(CrystalLLM::Protocol.class),
        "files"      => CrystalLLM::Protocols::ElevenLabs::Assets.as(CrystalLLM::Protocol.class),
        "voices"     => CrystalLLM::Protocols::ElevenLabs::Voices.as(CrystalLLM::Protocol.class),
      })
      CrystalLLM::Providers::ElevenLabs.slug.should eq("elevenlabs")
      CrystalLLM::Providers::ElevenLabs.configuration_options.should eq(%w[elevenlabs_api_key elevenlabs_api_base])
      CrystalLLM::Providers::ElevenLabs.configuration_requirements.should eq(%w[elevenlabs_api_key])
      ElevenLabsSpec.provider.files?.should be_true
    end
  end

  describe "bundled catalog" do
    it "knows the Eleven v4 speech models" do
      ElevenLabsSpec.register("http://127.0.0.1:9")

      %w[eleven_v4 eleven_v4_turbo].each do |id|
        model = CrystalLLM.models.find(id, provider: :elevenlabs)
        model.provider.should eq("elevenlabs")
        model.capabilities.should contain("speech_generation")
      end
    end
  end

  describe "operation routing" do
    it "refuses to chat" do
      expect_raises(CrystalLLM::Error, "ElevenLabs doesn't support chat") do
        ElevenLabsSpec.provider.complete([FakeLLM.user("Hello")], tools: FakeLLM.tools, temperature: nil,
          model: CrystalLLM::Model.default("eleven_v3", "elevenlabs"))
      end
    end

    it "refuses to embed" do
      ElevenLabsSpec.register("http://127.0.0.1:9")

      expect_raises(CrystalLLM::Error, "ElevenLabs doesn't support embeddings") do
        CrystalLLM.embed("Hello", model: "eleven_v3", provider: :elevenlabs)
      end
    end

    it "has no chat model to fall back on" do
      ElevenLabsSpec.register("http://127.0.0.1:9")

      expect_raises(CrystalLLM::ModelNotFoundError) { CrystalLLM.chat(provider: :elevenlabs) }
    end

    it "routes image generation through the Image and Video API" do
      model = ElevenLabsSpec::IMAGE_MODEL
      routes = ->(route : String, _base : String, _count : Int32) do
        case route
        when "POST /v1/flows/image"
          {200, "application/json", {id: "generation_ruby", status: "pending"}.to_json}
        when "GET /v1/flows/image/generation_ruby"
          {200, "application/json", {id: "generation_ruby", status: "completed",
                                     content_url: "https://images.example.test/ruby.png",
                                     content_mime_type: "image/png"}.to_json}
        end
      end
      ElevenLabsSpec.with_routes(routes) do |base, requests|
        ElevenLabsSpec.register(base)

        image = CrystalLLM.paint("A ruby", model: model, provider: :elevenlabs, assume_model_exists: true)

        image.model.should eq(model)
        image.mime_type.should eq("image/png")
        posts = requests.select { |request| request.method == "POST" }
        posts.size.should eq(1)
        JSON.parse(posts.first.body).should eq(JSON.parse({model_id: model, prompt: "A ruby"}.to_json))
      end
    end
  end
end
