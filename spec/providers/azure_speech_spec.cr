# ported from spec/ruby_llm/providers/azure_speech_spec.rb @ ruby_llm 2.2.3
#
# ruby_llm stubs the contoso host; here a local server stands in for the
# resource. A list of candidate languages goes in
# `provider_options: {locales: [...]}`, since `language:` is one locale in
# CrystalLLM. The four live examples are not ported.
require "../spec_helper"
require "../support/azure_provider"

private MODEL = CrystalLLM::Providers::Azure::FAST_TRANSCRIPTION_MODEL
private URL   = "/speechtotext/transcriptions:transcribe?api-version=2025-10-15"

private def candidates : Hash(String, JSON::Any)
  AzureSpec.json({locales: %w[en-US it-IT]}).as_h
end

describe CrystalLLM::Providers::Azure do
  before_each { CrystalLLM::Provider.register(:azure, CrystalLLM::Providers::Azure) }

  describe "fast transcription" do
    it "posts to Azure AI Speech on the resource host with the resource key" do
      reply = FakeLLM.json({durationMilliseconds: 3700, combinedPhrases: [{text: "Ruby."}],
                            phrases: [{text: "Ruby.", locale: "en-US"}]})
      AzureSpec.with_server(reply) do |base, requests|
        AzureSpec.configure("#{base}/openai/v1")
        AudioSpec.with_file do |audio_path|
          transcription = CrystalLLM.transcribe(audio_path, model: MODEL, provider: :azure,
            provider_options: candidates)

          requests.size.should eq(1)
          requests.first.resource.should eq(URL)
          requests.first.headers["Ocp-Apim-Subscription-Key"].should eq("test-key")
          requests.first.body.should contain(%(name="audio"))
          requests.first.body.should contain(%("locales":["en-US","it-IT"]))
          {transcription.text, transcription.language, transcription.duration}.should eq({"Ruby.", "en-US", 3.7})
        end
      end
    end

    it "sends one language as its locale" do
      reply = FakeLLM.json({durationMilliseconds: 1000, combinedPhrases: [{text: "Ruby."}], phrases: [] of String})
      AzureSpec.with_server(reply) do |base, requests|
        AzureSpec.configure(base)
        AudioSpec.with_file do |audio_path|
          CrystalLLM.transcribe(audio_path, model: MODEL, provider: :azure, language: "en-US", prompt: "Ruby")

          requests.first.body.should contain(%("locales":["en-US"]))
          requests.first.body.should contain(%("phraseList":{"phrases":["Ruby"]}))
          requests.first.body.should contain(%("profanityFilterMode":"None"))
        end
      end
    end

    it "routes fast transcription to Azure AI Speech even when another protocol is configured" do
      provider = AzureSpec.provider("https://contoso.services.ai.azure.com", api_key: "test-key", protocol: "responses")

      provider.spec_resolve_protocol(nil, CrystalLLM::Model.default(MODEL, "azure"),
        CrystalLLM::Provider::Request.new(operation: "transcribe")).should eq(CrystalLLM::Protocols::Azure::Speech)
    end

    {
      "https://solco-dictation.cognitiveservices.azure.com/"  => "https://solco-dictation.cognitiveservices.azure.com",
      "https://acme.services.ai.azure.com/api/projects/notes" => "https://acme.services.ai.azure.com",
      "https://swedencentral.api.cognitive.microsoft.com"     => "https://swedencentral.api.cognitive.microsoft.com",
      "https://speech.internal.example:8443/openai/v1"        => "https://speech.internal.example:8443",
    }.each do |base, host|
      it "calls Azure AI Speech on #{host} for #{base}" do
        AzureSpec.provider(base, api_key: "test-key").azure_speech_transcription_url
          .should eq("#{host}/speechtotext/transcriptions:transcribe?api-version=2025-10-15")
      end
    end

    it "leaves the resource key out when an Entra ID token signs the request" do
      provider = AzureSpec.provider("https://contoso.services.ai.azure.com", api_key: nil, auth_token: "token")

      provider.azure_speech_headers.should eq({} of String => String)
    end

    it "returns an empty transcript when Azure identifies no language" do
      reply = FakeLLM.json({code: "UnprocessableEntity", message: "No language was identified.",
                            innerError: {code: "NoLanguageIdentified"}}, status: 422)
      AzureSpec.with_server(reply) do |base, _requests|
        AzureSpec.configure(base)
        AudioSpec.with_file do |audio_path|
          transcription = CrystalLLM.transcribe(audio_path, model: MODEL, provider: :azure,
            provider_options: candidates)

          {transcription.text, transcription.language, transcription.duration}.should eq({"", nil, nil})
        end
      end
    end

    it "still raises other unprocessable requests" do
      reply = FakeLLM.json({code: "UnprocessableEntity", message: "Bad audio.", innerError: {code: "InvalidAudio"}},
        status: 422)
      AzureSpec.with_server(reply) do |base, _requests|
        AzureSpec.configure(base)
        AudioSpec.with_file do |audio_path|
          expect_raises(CrystalLLM::Error) do
            CrystalLLM.transcribe(audio_path, model: MODEL, provider: :azure, provider_options: candidates)
          end
        end
      end
    end

    it "rejects options the endpoint cannot carry" do
      AzureSpec.with_server(FakeLLM.json({combinedPhrases: [] of String})) do |base, requests|
        AzureSpec.configure(base)
        AudioSpec.with_file do |audio_path|
          expect_raises(ArgumentError, /format/) do
            CrystalLLM.transcribe(audio_path, model: MODEL, provider: :azure, format: "srt")
          end
          expect_raises(ArgumentError, /temperature/) do
            CrystalLLM.transcribe(audio_path, model: MODEL, provider: :azure, temperature: 0.2)
          end
          requests.should be_empty
        end
      end
    end

    it "does not stream" do
      AzureSpec.with_server(FakeLLM.json({combinedPhrases: [] of String})) do |base, requests|
        AzureSpec.configure(base)
        AudioSpec.with_file do |audio_path|
          expect_raises(CrystalLLM::Error) do
            CrystalLLM.transcribe(audio_path, model: MODEL, provider: :azure) { |_chunk| }
          end
          requests.should be_empty
        end
      end
    end

    it "lists fast transcription in the catalog" do
      provider = AzureSpec.provider("https://contoso.openai.azure.com/openai/v1", api_key: "test-key")
      models = CrystalLLM::Providers::Azure::ChatCompletions.new(provider)
        .parse_list_models_response(AzureSpec.response({data: [] of String}), "azure")

      models.map(&.id).should eq([MODEL])
      models.first.capabilities.should contain("transcription")
    end
  end
end
