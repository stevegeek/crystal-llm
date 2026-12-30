# ported from spec/ruby_llm/providers/ollama_cloud_spec.rb @ ruby_llm 2.3.0
require "../spec_helper"
require "../support/compatible_providers"
require "../support/judge_helpers"

private def config(base : String? = nil) : CrystalLLM::Configuration
  CompatSpec.config do |config|
    config.ollama_cloud_api_key = "test-key"
    config.ollama_cloud_api_base = base
  end
end

private def provider(base : String? = nil) : CrystalLLM::Providers::OllamaCloud
  CrystalLLM::Providers::OllamaCloud.new(config(base))
end

private def protocol : CrystalLLM::Providers::OllamaCloud::ChatCompletions
  CrystalLLM::Providers::OllamaCloud::ChatCompletions.new(provider, CompatSpec.model("gpt-oss:120b", "ollama_cloud"))
end

private def catalog : CrystalLLM::Transport::Response
  CompatSpec.response({data: [{id: "gpt-oss:120b", created: 1_754_352_000, owned_by: "ollama"}]})
end

private QUESTIONS = %({"urgent": {"type": "probability", "instructions": "Is this urgent?"}})

# Points the global configuration at a server that answers 404 to anything,
# runs the block, and expects it to raise without a request.
private def expect_unsupported(label : String, &block : String ->) : Nil
  not_found = FakeLLM.json({error: "path not found"}, status: 404)
  CompatSpec.with_server(not_found) do |base, requests|
    CrystalLLM::Provider.register(:ollama_cloud, CrystalLLM::Providers::OllamaCloud)
    CompatSpec.configure do |config|
      config.ollama_cloud_api_key = "test"
      config.ollama_cloud_api_base = "#{base}/v1"
    end

    expect_raises(CrystalLLM::Error, "OllamaCloud doesn't support #{label}") { block.call(base) }
    requests.should be_empty
  end
end

private def audio : CrystalLLM::Attachment
  CrystalLLM::Attachment.new(IO::Memory.new("RIFF wav bytes"), filename: "ruby.wav")
end

describe CrystalLLM::Providers::OllamaCloud do
  it "speaks the Ollama dialect of Chat Completions" do
    CrystalLLM::Providers::OllamaCloud.protocols.should eq({
      "chat_completions" => CrystalLLM::Providers::OllamaCloud::ChatCompletions,
      "system_one"       => CrystalLLM::Providers::OllamaCloud::SystemOne,
      "web"              => CrystalLLM::Protocols::Ollama::Web,
    })
    (CrystalLLM::Providers::OllamaCloud::ChatCompletions < CrystalLLM::Providers::Ollama::ChatCompletions)
      .should be_true
    (CrystalLLM::Providers::OllamaCloud::SystemOne < CrystalLLM::Providers::Ollama::SystemOne).should be_true
  end

  it "declares provider configuration" do
    CrystalLLM::Providers::OllamaCloud.configuration_options.should eq(%w[ollama_cloud_api_key ollama_cloud_api_base])
    CrystalLLM::Providers::OllamaCloud.configuration_requirements.should eq(%w[ollama_cloud_api_key])
  end

  it "defaults to the ollama.com endpoint and sends a bearer token" do
    provider.api_base.should eq("https://ollama.com/v1")
    provider.headers.should eq({"Authorization" => "Bearer test-key"})
  end

  it "talks to a configured endpoint instead of the default" do
    provider("https://ollama-proxy.example.com/v1").api_base.should eq("https://ollama-proxy.example.com/v1")
  end

  it "is a remote provider, unlike local Ollama" do
    CrystalLLM::Provider.register(:ollama_cloud, CrystalLLM::Providers::OllamaCloud)

    CrystalLLM::Providers::OllamaCloud.local?.should be_false
    CrystalLLM::Provider.providers["ollama_cloud"].should eq(CrystalLLM::Providers::OllamaCloud)
    CrystalLLM::Providers::OllamaCloud.slug.should eq("ollama_cloud")
    CrystalLLM::Providers::OllamaCloud.remote?.should be_true
  end

  it "requires an API key" do
    CrystalLLM::Providers::OllamaCloud.configured?(CrystalLLM::Configuration.new).should be_false
    CrystalLLM::Providers::OllamaCloud.configured?(config).should be_true
  end

  it "allows model ids missing from the registry" do
    CrystalLLM::Providers::OllamaCloud.assume_models_exist?.should be_true
  end

  it "reports as ollama to OpenTelemetry and reads the models.dev ollama-cloud catalog" do
    CrystalLLM::Providers::OllamaCloud.open_telemetry_name.should eq("ollama")
    CrystalLLM::Providers::OllamaCloud.models_dev_provider_ids.should eq(%w[ollama-cloud])
  end

  describe "model listing" do
    it "reads the cloud catalog without the local -cloud suffix" do
      models = protocol.parse_list_models_response(catalog, "ollama_cloud")

      models.map(&.id).should eq(["gpt-oss:120b"])
      models.first.provider.should eq("ollama_cloud")
      models.first.capabilities.should eq(%w[streaming])
    end

    it "reports no structured output, which Ollama Cloud does not support" do
      models = protocol.parse_list_models_response(catalog, "ollama_cloud",
        details: {"gpt-oss:120b" => %w[completion tools thinking]})

      models.first.capabilities.should eq(%w[streaming function_calling reasoning])
      models.first.supports?(:structured_output).should be_false
    end

    it "leaves vision to the models that /api/show says have it" do
      models = protocol.parse_list_models_response(catalog, "ollama_cloud",
        details: {"gpt-oss:120b" => %w[completion tools thinking]})

      models.first.supports?(:vision).should be_false
      models.first.modalities.input.should eq(%w[text])
    end
  end

  describe "chat" do
    it "posts to chat/completions with the bearer token" do
      CompatSpec.with_server(CompatSpec.completion("Hello", model: "gpt-oss:120b")) do |base, requests|
        message = provider("#{base}/v1").complete([CompatSpec.user("Hi")], tools: CompatSpec.tools,
          temperature: nil, model: CompatSpec.model("gpt-oss:120b", "ollama_cloud"))

        message.content.should eq("Hello")
        requests.first.resource.should eq("/v1/chat/completions")
        requests.first.headers["Authorization"].should eq("Bearer test-key")
        CompatSpec.body(requests.first)["messages"][0]["role"].should eq("user")
      end
    end
  end

  describe "operations ollama.com does not serve" do
    model = {model: "gemma4:31b", provider: :ollama_cloud, assume_model_exists: true}

    it "raises for embeddings without a request" do
      expect_unsupported("embeddings") { CrystalLLM.embed("Hello", **model) }
    end

    it "raises for speech without a request" do
      expect_unsupported("speech generation") { CrystalLLM.speak("Hello", **model) }
    end

    it "raises for streamed speech without a request" do
      expect_unsupported("speech generation") { CrystalLLM.speak("Hello", **model) { |_chunk| nil } }
    end

    it "raises for transcription without a request" do
      expect_unsupported("transcription") { CrystalLLM.transcribe(audio, **model) }
    end

    it "raises for streamed transcription without a request" do
      expect_unsupported("transcription") { CrystalLLM.transcribe(audio, **model) { |_chunk| nil } }
    end

    it "raises for image generation without a request" do
      expect_unsupported("image generation") { CrystalLLM.paint("A red ruby", **model) }
    end

    it "raises for moderation without a request" do
      expect_unsupported("moderation") { CrystalLLM.moderate("Hello", **model) }
    end

    it "raises for remote audio without downloading it" do
      expect_unsupported("transcription") { |base| CrystalLLM.transcribe("#{base}/assets/ruby.wav", **model) }
    end

    it "raises for streamed remote audio without downloading it" do
      expect_unsupported("transcription") do |base|
        CrystalLLM.transcribe("#{base}/assets/ruby.wav", **model) { |_chunk| nil }
      end
    end

    it "raises for a remote image to edit without downloading it" do
      expect_unsupported("image generation") do |base|
        CrystalLLM.paint("Make it blue", **model, with: "#{base}/assets/ruby.png")
      end
    end

    it "raises for an image to embed before looking at it" do
      expect_unsupported("embeddings") do |base|
        CrystalLLM.embed("Hello", **model, with: "#{base}/assets/ruby.png")
      end
    end

    it "raises for a local image to moderate without reading it" do
      # The file is gone by the time of the call, so reading it would raise.
      path = File.tempname("ollama-cloud", ".png")
      File.copy(Path[CompatSpec::FIXTURES, "ruby.png"], path)
      image = CrystalLLM::Attachment.new(path)
      File.delete(path)

      expect_unsupported("moderation") { CrystalLLM.moderate("Hello", **model, with: image) }
    end

    it "raises for a remote image to moderate without downloading it" do
      expect_unsupported("moderation") do |base|
        CrystalLLM.moderate("Hello", **model, with: "#{base}/assets/ruby.png")
      end
    end
  end

  describe "judgments" do
    it "judges through System One" do
      CompatSpec.with_server(FakeLLM.json({model: "clef:27b", answers: {urgent: {type: "noul", noul: 0.7}}})) do |base, requests|
        judgment = provider("#{base}/v1").judge("Help", questions: JudgeSpec.questions(QUESTIONS),
          model: CompatSpec.model("clef:27b", "ollama_cloud"))

        judgment["urgent"].as(CrystalLLM::Probability).probability.should eq(0.7)
        requests.first.resource.should eq("/v1/systemone")
      end
    end

    it "posts to systemone and raises what the API answers" do
      refusal = FakeLLM.json({error: "this model is not included in your free usage, add usage credits to pay " \
                                     "as you go"}, status: 402)
      CompatSpec.with_server(refusal) do |base, requests|
        CrystalLLM::Provider.register(:ollama_cloud, CrystalLLM::Providers::OllamaCloud)
        CompatSpec.configure do |config|
          config.ollama_cloud_api_key = "test"
          config.ollama_cloud_api_base = "#{base}/v1"
        end

        expect_raises(CrystalLLM::PaymentRequiredError, /not included in your free usage/) do
          CrystalLLM::Judgment.judge("Help", model: "clef:27b", provider: :ollama_cloud,
            assume_model_exists: true, questions: JudgeSpec.questions(QUESTIONS))
        end
        requests.first.resource.should eq("/v1/systemone")
      end
    end
  end
end
