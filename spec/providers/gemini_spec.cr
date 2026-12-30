# ported from the Gemini examples of spec/ruby_llm/provider_spec.rb,
# provider_api_base_spec.rb, provider_account_identity_spec.rb,
# provider_capability_augmenters_spec.rb, and error_spec.rb @ ruby_llm 2.3.0
require "../spec_helper"
require "../support/gemini_provider"

private alias Gemini = CrystalLLM::Providers::Gemini

private DEFAULT_BASE = "https://generativelanguage.googleapis.com/v1beta"

private def request(operation : String? = nil) : CrystalLLM::Provider::Request
  CrystalLLM::Provider::Request.new(operation: operation)
end

private def provider_with(api_base : String?) : Gemini
  config = CrystalLLM::Configuration.new
  config.gemini_api_key = "key"
  config.gemini_api_base = api_base
  Gemini.new(config)
end

private def identity(key : String, api_base : String? = nil) : String?
  config = CrystalLLM::Configuration.new
  config.gemini_api_key = key
  config.gemini_api_base = api_base
  Gemini.new(config).account_identity
end

private def gemini_model(pricing : String, id : String = "gemini-test") : CrystalLLM::Model
  model_from(%({"id": #{id.to_json}, "name": #{id.to_json}, "provider": "gemini", "pricing": #{pricing}}))
end

private def modalities(input : Array(String), output : Array(String) = %w[text]) : Hash(String, JSON::Any)
  {"input"  => JSON::Any.new(input.map { |value| JSON::Any.new(value) }),
   "output" => JSON::Any.new(output.map { |value| JSON::Any.new(value) })}
end

describe CrystalLLM::Providers::Gemini do
  describe "registration" do
    it "registers generateContent with batches first, then Interactions, decisions, live transcription, files, stores, research, and voices" do
      Gemini.protocols.keys.should eq(%w[gemini interactions decisions live_transcription files vector_stores research
        voices])
      Gemini.default_protocol.should eq("gemini")
      (Gemini.protocols["gemini"] < CrystalLLM::Protocols::Gemini).should be_true
      Gemini.protocols["gemini"].batches?.should be_true
      Gemini.protocols["interactions"].should eq(CrystalLLM::Protocols::Interactions)
      Gemini.protocols["research"].should eq(CrystalLLM::Protocols::Interactions::Research)
      Gemini.protocols["decisions"].should eq(CrystalLLM::Protocols::Gemini::Decisions)
      Gemini.protocols["live_transcription"].should eq(CrystalLLM::Protocols::Gemini::LiveTranscription)
      Gemini.protocols["files"].should eq(CrystalLLM::Protocols::Gemini::Files)
    end

    it "registers as gemini" do
      CrystalLLM::Provider.register(:gemini, Gemini)

      CrystalLLM::Provider.resolve(:gemini).should eq(Gemini)
      Gemini.slug.should eq("gemini")
      Gemini.display_name.should eq("Gemini")
    end

    it "declares its configuration and telemetry names" do
      Gemini.configuration_options.should eq(%w[gemini_api_key gemini_api_base])
      Gemini.configuration_requirements.should eq(%w[gemini_api_key])
      Gemini.configured?(CrystalLLM::Configuration.new).should be_false
      Gemini.configured?(GeminiSpec.config).should be_true
      Gemini.models_dev_provider_ids.should eq(%w[google])
      Gemini.open_telemetry_name.should eq("gcp.gemini")
      CrystalLLM::Configuration.new.gemini_protocol.should be_nil
    end

    it "refuses to start without a key" do
      expect_raises(CrystalLLM::ConfigurationError, /gemini_api_key/) do
        Gemini.new(CrystalLLM::Configuration.new)
      end
    end
  end

  describe "#protocol_for" do
    it "routes judgments to decisions and videos to Interactions" do
      provider = GeminiSpec.provider
      model = GeminiSpec.model

      provider.protocol_for(model, request("judge")).should eq(CrystalLLM::Protocols::Gemini::Decisions)
      provider.protocol_for(model, request("animate")).should eq(CrystalLLM::Protocols::Interactions)
    end

    it "routes the dedicated transcription models to their own protocols" do
      provider = GeminiSpec.provider

      provider.protocol_for(GeminiSpec.model("gemini-3.5-transcribe"), request("transcribe"))
        .should eq(CrystalLLM::Protocols::Interactions)
      provider.protocol_for(GeminiSpec.model("gemini-3.5-transcribe-live"), request("transcribe"))
        .should eq(CrystalLLM::Protocols::Gemini::LiveTranscription)
    end

    it "uses generateContent for everything else" do
      provider = GeminiSpec.provider
      model = GeminiSpec.model

      [nil, "embed", "paint", "transcribe", "speak", "cache", "tokenize"].each do |operation|
        provider.protocol_for(model, request(operation)).should eq(Gemini.protocols["gemini"])
      end
    end
  end

  describe "#api_base" do
    it "defaults to the v1beta endpoint and honours a custom base" do
      GeminiSpec.provider.api_base.should eq(DEFAULT_BASE)
      provider_with("https://gemini-proxy.example.com/v1").api_base.should eq("https://gemini-proxy.example.com/v1")
    end

    it "uses the documented form as given, with or without a trailing slash" do
      [DEFAULT_BASE, "#{DEFAULT_BASE}/"].map { |form| provider_with(form).api_base }
        .should eq([DEFAULT_BASE, "#{DEFAULT_BASE}/"])
    end

    it "raises for a base ending in /models/gemini-2.5-flash:generateContent, naming the expected form" do
      form = "#{DEFAULT_BASE}/models/gemini-2.5-flash:generateContent/"

      expect_raises(CrystalLLM::ConfigurationError,
        "gemini_api_base should look like #{DEFAULT_BASE} (without /models/gemini-2.5-flash:generateContent), " \
        "got #{form.inspect}") do
        provider_with(form)
      end
    end

    it "raises for a base without a scheme" do
      expect_raises(CrystalLLM::ConfigurationError,
        /\Agemini_api_base should look like .+, starting with http:\/\/ or https:\/\/, got/) do
        provider_with(DEFAULT_BASE.lchop("https://"))
      end
    end

    it "ignores a query string when looking for an endpoint path" do
      expect_raises(CrystalLLM::ConfigurationError, /without .*:streamGenerateContent\)/) do
        provider_with("#{DEFAULT_BASE}/models/gemini-2.5-flash:streamGenerateContent?alt=sse")
      end
    end
  end

  describe "#headers" do
    it "sends the key as x-goog-api-key" do
      GeminiSpec.provider.headers.should eq({"x-goog-api-key" => "test-key"})
    end
  end

  describe "#account_identity" do
    it "identifies a gemini account by its API key and endpoint" do
      account = identity("sk-one").not_nil!

      account.should match(/\A[0-9a-f]{64}\z/)
      account.should_not contain("sk-one")
      identity("sk-one").should eq(account)
      identity("sk-two").should_not eq(account)
      identity("sk-one", "https://other.test").should_not eq(account)
    end
  end

  describe "capabilities" do
    it "adds tool choice to models that call functions" do
      augmenter = Gemini.capabilities.not_nil!

      augmenter.augment(%w[function_calling], model_id: "gemini-test", modalities: {} of String => JSON::Any)
        .should eq(%w[function_calling tool_choice])
      augmenter.augment(%w[vision], model_id: "gemini-test", modalities: {} of String => JSON::Any)
        .should eq(%w[vision])
    end

    it "uses Google modality facts without classifying embedding operations as transcription" do
      augmenter = Gemini.capabilities.not_nil!

      augmenter.augment([] of String, model_id: "gemini-test", modalities: modalities(%w[audio]))
        .should contain("transcription")
      augmenter.augment([] of String, model_id: "gemini-embedding-test", modalities: modalities(%w[audio]))
        .should_not contain("transcription")
    end
  end

  describe "batch pricing" do
    it "uses half-price inference" do
      model = gemini_model(%({"text_tokens": {"standard": {"input_per_million": 1, "output_per_million": 5}}}),
        id: "test-model")
      tokens = CrystalLLM::Tokens.new(input: 1_000, output: 2_000)

      GeminiSpec.provider.batch_cost(tokens, model: model).total.not_nil!.should be_close(0.0055, 1e-12)
    end

    it "does not combine Gemini batch and context-cache discounts" do
      model = gemini_model(%({"text_tokens": {"standard": {"input_per_million": 1, "output_per_million": 5,
        "cache_read_input_per_million": 0.1}}}))
      tokens = CrystalLLM::Tokens.new(input: 1_000, output: 2_000, cache_read: 3_000)

      cost = GeminiSpec.provider.batch_cost(tokens, model: model)

      cost.input.should eq(0.0005)
      cost.output.should eq(0.005)
      cost.cache_read.not_nil!.should be_close(0.0003, 1e-12)
      cost.total.not_nil!.should be_close(0.0058, 1e-12)
    end

    it "uses explicit batch rates before provider defaults" do
      model = gemini_model(%({"text_tokens": {
        "standard": {"input_per_million": 1, "output_per_million": 5, "cache_read_input_per_million": 0.1},
        "batch": {"input_per_million": 0.4, "output_per_million": 2, "cache_read_input_per_million": 0.02}}}),
        id: "test-model")
      tokens = CrystalLLM::Tokens.new(input: 1_000, output: 2_000, cache_read: 3_000)

      cost = GeminiSpec.provider.batch_cost(tokens, model: model)

      cost.input.should eq(0.0004)
      cost.output.should eq(0.004)
      cost.cache_read.not_nil!.should be_close(0.00006, 1e-12)
      cost.total.not_nil!.should be_close(0.00446, 1e-12)
    end
  end

  describe "an error's request shape" do
    it "describes the request through the protocol that rendered it" do
      error = CrystalLLM::BadRequestError.new("Invalid request")
      error.request_protocol = GeminiSpec.protocol
      error.request_payload = json_hash(%({"contents": [{"role": "user", "parts": [{"text": "secret question"}]}]}))

      error.request_shape.not_nil!.turns.map(&.to_s).should eq(["#0 user: text (15 chars)"])
      error.message.should eq("Invalid request")
    end
  end
end
