# ported from spec/ruby_llm/voice_spec.rb @ ruby_llm 2.3.0
#
# A local server answers the requests webmock stubs upstream.
require "./spec_helper"
require "./support/stub_server"

private alias Voice = CrystalLLM::Voice

private SAMPLE  = File.expand_path("fixtures/ruby.wav", __DIR__)
private CONSENT = File.expand_path("fixtures/ruby.mp3", __DIR__)

# The names of a form's fields, in order.
private def field_names(request : TransportSpec::Request) : Array(String)
  request.body.scrub.scan(/ name="([^"]+)"/).map { |match| match[1] }
end

private def encoded(path : String) : String
  Base64.strict_encode(File.read(path))
end

private MISTRAL_VOICE = {id: "b6e6e6a1", name: "Narrator", type: "custom", user_id: "user_1",
                         created_at: "2026-12-18T10:00:00Z"}
private XAI_VOICE = {voice_id: "nlbqfwie", name: "Narrator", language: "en",
                     created_at: "2026-04-26T18:56:34.872993+00:00"}
private CLONED = {voice_id: "c38kUX8pkfYO2kHyqfFy", requires_verification: false}

describe CrystalLLM::Voice do
  describe "with ElevenLabs" do
    it "clones a voice from a sample with instant voice cloning" do
      StubServer.with("elevenlabs") do |context, stubs|
        request = stubs.on("POST", "/v1/voices/add", CLONED)

        voice = Voice.create(name: "Narrator", sample: SAMPLE, provider: :elevenlabs, context: context)

        request.count.should eq(1)
        field_names(request.requests.first).should eq(%w[name files])
        request.requests.first.body.scrub.should contain("Narrator")
        voice.id.should eq("c38kUX8pkfYO2kHyqfFy")
        voice.name.should eq("Narrator")
        voice.provider.should eq("elevenlabs")
        voice.metadata["requires_verification"].should eq(false)
      end
    end

    it "sends provider options as form fields" do
      StubServer.with("elevenlabs") do |context, stubs|
        request = stubs.on("POST", "/v1/voices/add", CLONED)

        Voice.create(name: "Narrator", sample: SAMPLE, provider: :elevenlabs, context: context,
          provider_options: {remove_background_noise: true})

        field_names(request.requests.first).should eq(%w[name remove_background_noise files])
      end
    end

    it "returns the name the voice was created with when an option overrides it" do
      StubServer.with("elevenlabs") do |context, stubs|
        request = stubs.on("POST", "/v1/voices/add", CLONED)

        voice = Voice.create(name: "Narrator", sample: SAMPLE, provider: :elevenlabs, context: context,
          provider_options: {name: "Other"})

        request.requests.first.body.scrub.should contain("Other")
        request.requests.first.body.scrub.should_not contain("Narrator")
        voice.name.should eq("Other")
      end
    end

    it "rejects a consent recording it cannot carry" do
      StubServer.with("elevenlabs") do |context|
        expect_raises(ArgumentError, /does not accept consent/) do
          Voice.create(name: "Narrator", sample: SAMPLE, consent: CONSENT, provider: :elevenlabs, context: context)
        end
      end
    end

    it "finds a voice" do
      StubServer.with("elevenlabs") do |context, stubs|
        stubs.on("GET", "/v1/voices/21m00Tcm4TlvDq8ikWAM",
          {voice_id: "21m00Tcm4TlvDq8ikWAM", name: "Rachel", category: "cloned", created_at_unix: 1_765_000_000})

        voice = Voice.find("21m00Tcm4TlvDq8ikWAM", provider: :elevenlabs, context: context)

        voice.id.should eq("21m00Tcm4TlvDq8ikWAM")
        voice.name.should eq("Rachel")
        voice.created_at.should eq(Time.unix(1_765_000_000))
      end
    end

    it "lists the account's own voices across pages" do
      StubServer.with("elevenlabs") do |context, stubs|
        stubs.on("GET", "/v2/voices?voice_type=personal&page_size=100",
          {voices: [{voice_id: "a", name: "One"}], has_more: true, total_count: 2, next_page_token: "next"})
        stubs.on("GET", "/v2/voices?voice_type=personal&page_size=100&next_page_token=next",
          {voices: [{voice_id: "b", name: "Two"}], has_more: false, total_count: 2, next_page_token: nil})

        Voice.all(provider: :elevenlabs, context: context).map(&.id).should eq(%w[a b])
      end
    end

    it "deletes a voice it created" do
      StubServer.with("elevenlabs") do |context, stubs|
        stubs.on("POST", "/v1/voices/add", CLONED)
        request = stubs.on("DELETE", "/v1/voices/c38kUX8pkfYO2kHyqfFy", {status: "ok"})

        voice = Voice.create(name: "Narrator", sample: SAMPLE, provider: :elevenlabs, context: context)

        voice.delete.should be(voice)
        request.count.should eq(1)
      end
    end
  end

  describe "with Mistral" do
    it "creates a voice from a base64 sample and its language" do
      StubServer.with("mistral") do |context, stubs|
        request = stubs.on("POST", "/v1/audio/voices", MISTRAL_VOICE)

        voice = Voice.create(name: "Narrator", sample: SAMPLE, language: "en", provider: :mistral, context: context)

        request.body.should eq(JSON.parse(
          {name: "Narrator", sample_audio: encoded(SAMPLE), sample_filename: "ruby.wav", languages: ["en"]}.to_json))
        voice.id.should eq("b6e6e6a1")
        voice.name.should eq("Narrator")
        voice.created_at.should eq(Time.utc(2026, 12, 18, 10))
      end
    end

    it "leaves the languages out when none is given" do
      StubServer.with("mistral") do |context, stubs|
        request = stubs.on("POST", "/v1/audio/voices", MISTRAL_VOICE)

        Voice.create(name: "Narrator", sample: SAMPLE, provider: :mistral, context: context)

        request.body.as_h.has_key?("languages").should be_false
      end
    end

    it "finds a voice" do
      StubServer.with("mistral") do |context, stubs|
        stubs.on("GET", "/v1/audio/voices/b6e6e6a1", MISTRAL_VOICE)

        Voice.find("b6e6e6a1", provider: :mistral, context: context).name.should eq("Narrator")
      end
    end

    it "lists custom voices through the cursor-paginated endpoint" do
      StubServer.with("mistral") do |context, stubs|
        stubs.on("GET", "/v2/audio/voices?type=custom&page_size=100", {data: [MISTRAL_VOICE], next_page_token: "abc"})
        stubs.on("GET", "/v2/audio/voices?type=custom&page_size=100&page_token=abc",
          {data: [MISTRAL_VOICE.merge(id: "c7f7")], next_page_token: nil})

        Voice.all(provider: :mistral, context: context).map(&.id).should eq(%w[b6e6e6a1 c7f7])
      end
    end

    it "deletes a voice by id" do
      StubServer.with("mistral") do |context, stubs|
        request = stubs.on("DELETE", "/v1/audio/voices/b6e6e6a1", MISTRAL_VOICE)

        Voice.delete("b6e6e6a1", provider: :mistral, context: context).should be_nil
        request.count.should eq(1)
      end
    end
  end

  describe "with xAI" do
    it "clones a voice from a reference clip with its fields before the file" do
      StubServer.with("xai") do |context, stubs|
        request = stubs.on("POST", "/v1/custom-voices", XAI_VOICE, status: 201)

        voice = Voice.create(name: "Narrator", sample: SAMPLE, language: "en", provider: :xai, context: context)

        field_names(request.requests.first).should eq(%w[name language file])
        voice.id.should eq("nlbqfwie")
        voice.name.should eq("Narrator")
        voice.created_at.not_nil!.at_beginning_of_second.should eq(Time.utc(2026, 4, 26, 18, 56, 34))
      end
    end

    it "lists custom voices across pages" do
      StubServer.with("xai") do |context, stubs|
        stubs.on("GET", "/v1/custom-voices?limit=1000", {voices: [XAI_VOICE], pagination_token: "p2"})
        stubs.on("GET", "/v1/custom-voices?limit=1000&pagination_token=p2",
          {voices: [XAI_VOICE.merge(voice_id: "q8rstuvw")], pagination_token: nil})

        Voice.all(provider: :xai, context: context).map(&.id).should eq(%w[nlbqfwie q8rstuvw])
      end
    end

    it "finds and deletes a voice" do
      StubServer.with("xai") do |context, stubs|
        stubs.on("GET", "/v1/custom-voices/nlbqfwie", XAI_VOICE)
        request = stubs.on("DELETE", "/v1/custom-voices/nlbqfwie", {deleted: true})

        Voice.find("nlbqfwie", provider: :xai, context: context).delete

        request.count.should eq(1)
      end
    end
  end

  describe "with Gemini" do
    it "stores a replicated voice from the sample and the consent recording" do
      StubServer.with("gemini") do |context, stubs|
        request = stubs.on("POST", "/v1beta/voices",
          {id: "voice_abc123def456", type: "replicated", display_name: "Narrator", model: "gemini-3.8-flash-tts",
           expire_time: "2027-12-18T10:00:00Z"})

        voice = Voice.create(name: "Narrator", sample: SAMPLE, consent: CONSENT, provider: :gemini, context: context,
          provider_options: {voice: {model: "gemini-3.8-flash-tts"}})

        request.body.should eq(JSON.parse({
          store: true,
          voice: {
            type:         "replicated",
            display_name: "Narrator",
            model:        "gemini-3.8-flash-tts",
            replicated:   {
              source_audio:  {mime_type: "audio/wav", data: encoded(SAMPLE)},
              consent_audio: {mime_type: "audio/mpeg", data: encoded(CONSENT)},
            },
          },
        }.to_json))
        voice.id.should eq("voice_abc123def456")
        voice.name.should eq("Narrator")
        voice.expires_at.should eq(Time.utc(2027, 12, 18, 10))
      end
    end

    it "leaves a missing consent recording for Gemini to reject" do
      StubServer.with("gemini") do |context, stubs|
        request = stubs.on("POST", "/v1beta/voices", {id: "voice_abc123def456", type: "replicated"})

        voice = Voice.create(name: "Narrator", sample: SAMPLE, provider: :gemini, context: context)

        request.body["voice"]["replicated"].as_h.has_key?("consent_audio").should be_false
        voice.name.should eq("Narrator")
      end
    end

    it "rejects a language it cannot carry" do
      StubServer.with("gemini") do |context|
        expect_raises(ArgumentError, /does not accept language/) do
          Voice.create(name: "Narrator", sample: SAMPLE, consent: CONSENT, language: "en", provider: :gemini,
            context: context)
        end
      end
    end

    it "lists only stored custom voices" do
      StubServer.with("gemini") do |context, stubs|
        stubs.on("GET", "/v1beta/voices?type=replicated&type=prompted&page_size=1000",
          {voices: [{id: "voice_a", type: "replicated"}], next_page_token: "n"})
        stubs.on("GET", "/v1beta/voices?type=replicated&type=prompted&page_size=1000&page_token=n",
          {voices: [{id: "voice_b", type: "prompted"}], next_page_token: ""})

        Voice.all(provider: :gemini, context: context).map(&.id).should eq(%w[voice_a voice_b])
      end
    end

    it "finds and deletes a voice" do
      StubServer.with("gemini") do |context, stubs|
        stubs.on("GET", "/v1beta/voices/voice_a", {id: "voice_a", type: "replicated", display_name: "Narrator"})
        request = stubs.on("DELETE", "/v1beta/voices/voice_a", {} of String => String)

        Voice.find("voice_a", provider: :gemini, context: context).delete

        request.count.should eq(1)
      end
    end
  end

  describe "with OpenAI" do
    it "records the consent first, then creates the voice with its id" do
      StubServer.with("openai") do |context, stubs|
        consent_request = stubs.on("POST", "/v1/audio/voice_consents",
          {id: "cons_1234", object: "audio.voice_consent", name: "Narrator", language: "en-US", created_at: 0})
        voice_request = stubs.on("POST", "/v1/audio/voices",
          {id: "voice_1234", object: "audio.voice", name: "Narrator", type: "audio_sample", created_at: 1_765_000_000})

        voice = Voice.create(name: "Narrator", sample: SAMPLE, consent: CONSENT, language: "en-US", provider: :openai,
          context: context)

        field_names(consent_request.requests.first).should eq(%w[name language recording])
        field_names(voice_request.requests.first).should eq(%w[name consent audio_sample])
        voice_request.requests.first.body.scrub.should contain("cons_1234")
        voice.id.should eq("voice_1234")
        voice.name.should eq("Narrator")
        voice.created_at.should eq(Time.unix(1_765_000_000))
      end
    end

    it "reuses an existing consent passed in its own vocabulary" do
      StubServer.with("openai") do |context, stubs|
        request = stubs.on("POST", "/v1/audio/voices", {id: "voice_1234", object: "audio.voice", name: "Narrator"})

        Voice.create(name: "Narrator", sample: SAMPLE, provider: :openai, context: context,
          provider_options: {consent: "cons_1234"})

        field_names(request.requests.first).should eq(%w[name consent audio_sample])
      end
    end

    it "refuses a consent recording and a consent id together before recording anything" do
      StubServer.with("openai") do |context, stubs|
        expect_raises(ArgumentError, /not both/) do
          Voice.create(name: "Narrator", sample: SAMPLE, consent: CONSENT, language: "en", provider: :openai,
            context: context, provider_options: {consent: "cons_1234"})
        end
        stubs.requests.should be_empty
      end
    end

    it "reads the sample before recording the consent" do
      StubServer.with("openai") do |context, stubs|
        expect_raises(File::NotFoundError) do
          Voice.create(name: "Narrator", sample: File.join(__DIR__, "missing.wav"), consent: CONSENT, language: "en",
            provider: :openai, context: context)
        end
        stubs.requests.should be_empty
      end
    end

    it "names the recorded consent when the voice cannot be created" do
      StubServer.with("openai") do |context, stubs|
        stubs.on("POST", "/v1/audio/voice_consents", {id: "cons_1234", object: "audio.voice_consent"})
        stubs.on("POST", "/v1/audio/voices", {error: {message: "The sample does not match the consent"}}, status: 400)

        error = expect_raises(CrystalLLM::BadRequestError, /does not match the consent.*consent: "cons_1234"/) do
          Voice.create(name: "Narrator", sample: SAMPLE, consent: CONSENT, language: "en", provider: :openai,
            context: context)
        end
        error.response.try(&.status).should eq(400)
      end
    end

    it "deletes a voice by id" do
      StubServer.with("openai") do |context, stubs|
        request = stubs.on("DELETE", "/v1/audio/voices/voice_1234",
          {id: "voice_1234", object: "audio.voice.deleted", deleted: true})

        Voice.delete("voice_1234", provider: :openai, context: context)

        request.count.should eq(1)
      end
    end

    it "raises for the lookups OpenAI does not offer" do
      StubServer.with("openai") do |context|
        expect_raises(CrystalLLM::Error, /doesn't support finding voices/) do
          Voice.find("voice_1234", provider: :openai, context: context)
        end
        expect_raises(CrystalLLM::Error, /doesn't support listing voices/) do
          Voice.all(provider: :openai, context: context)
        end
      end
    end
  end

  it "raises for a provider without custom voices" do
    StubServer.with("anthropic") do |context|
      expect_raises(CrystalLLM::Error, "anthropic doesn't support custom voices") do
        Voice.all(provider: :anthropic, context: context)
      end
    end
  end

  it "uses the provider of the default speech model when none is given" do
    StubServer.with("mistral") do |context, stubs|
      context.config.default_speech_model = "voxtral-mini-tts-latest"
      request = stubs.on("GET", "/v1/audio/voices/b6e6e6a1", {id: "b6e6e6a1", name: "Narrator"})

      Voice.find("b6e6e6a1", context: context)

      request.count.should eq(1)
    end
  end

  it "shows its id, provider, and name when inspected" do
    voice = Voice.new(id: "voice_1", provider: "gemini", name: "Narrator")

    %w[voice_1 gemini Narrator].each { |text| voice.inspect.should contain(text) }
    voice.to_s.should eq("voice_1")
  end

  it "rejects options only when creating a voice" do
    %w[gemini elevenlabs mistral xai].each do |slug|
      StubServer.with(slug) do |context|
        provider = CrystalLLM::Provider.resolve!(slug).new(context.config)

        provider.protocols["voices"].new(provider).rejected_options("upload").should be_empty
      end
    end
  end

  describe "when the provider fails" do
    it "never retries creating a voice, so a retry cannot create it twice" do
      StubServer.with("mistral") do |context, stubs|
        context.config.max_retries = 2
        request = stubs.on("POST", "/v1/audio/voices", status: 503)

        expect_raises(CrystalLLM::Error) do
          Voice.create(name: "Narrator", sample: SAMPLE, provider: :mistral, context: context)
        end
        request.count.should eq(1)
      end
    end

    it "never retries recording an OpenAI consent" do
      StubServer.with("openai") do |context, stubs|
        context.config.max_retries = 2
        request = stubs.on("POST", "/v1/audio/voice_consents", status: 503)

        expect_raises(CrystalLLM::Error) do
          Voice.create(name: "Narrator", sample: SAMPLE, consent: CONSENT, language: "en", provider: :openai,
            context: context)
        end
        request.count.should eq(1)
      end
    end
  end
end
