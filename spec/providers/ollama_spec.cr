# ported from spec/ruby_llm/providers/ollama_spec.rb @ ruby_llm 2.2.3
#
# Questions are built from their definitions with `JudgeSpec.questions`.
require "../spec_helper"
require "../support/compatible_providers"
require "../support/judge_helpers"

private API_BASE = "http://localhost:11434/v1"

private def config(base : String = API_BASE, key : String? = nil) : CrystalLLM::Configuration
  CompatSpec.config do |config|
    config.ollama_api_base = base
    config.ollama_api_key = key
  end
end

private def provider(base : String = API_BASE, key : String? = nil) : CrystalLLM::Providers::Ollama
  CrystalLLM::Providers::Ollama.new(config(base, key))
end

private def protocol(provider = provider) : CrystalLLM::Providers::Ollama::ChatCompletions
  CrystalLLM::Providers::Ollama::ChatCompletions.new(provider, CompatSpec.model("qwen3", "ollama"))
end

private def request(operation : String? = nil) : CrystalLLM::Provider::Request
  CrystalLLM::Provider::Request.new(operation: operation)
end

private def audio : CrystalLLM::Attachment
  CrystalLLM::Attachment.new(IO::Memory.new("RIFF wav bytes"), filename: "ruby.wav")
end

private def video : CrystalLLM::Attachment
  CrystalLLM::Attachment.new(IO::Memory.new("mp4 bytes"), filename: "ruby_clip.mp4")
end

private def render_embedding(text, attachments = [] of CrystalLLM::Attachment, dimensions : Int32? = nil) : JSON::Any
  JSON::Any.new(protocol.render_embedding_payload(text, model: "m", dimensions: dimensions, with: attachments))
end

private def listing(*ids : String) : CrystalLLM::Transport::Response
  CompatSpec.response({data: ids.map { |id| {id: id} }.to_a})
end

private def parse_models(response, details : Hash(String, Array(String))? = nil) : Array(CrystalLLM::Model)
  details ? protocol.parse_list_models_response(response, "ollama", details: details) : protocol.parse_list_models_response(response, "ollama")
end

private QUESTIONS = %({"urgent": {"type": "probability", "instructions": "Urgent?"}})

private def configure(base : String) : Nil
  CrystalLLM::Provider.register(:ollama, CrystalLLM::Providers::Ollama)
  CompatSpec.configure(&.ollama_api_base=("#{base}/v1"))
end

describe CrystalLLM::Providers::Ollama do
  describe "registration" do
    it "registers its protocols, Chat Completions first" do
      CrystalLLM::Provider.register(:ollama, CrystalLLM::Providers::Ollama)

      CrystalLLM::Provider.resolve(:ollama).should eq(CrystalLLM::Providers::Ollama)
      CrystalLLM::Providers::Ollama.protocols.should eq({
        "chat_completions" => CrystalLLM::Providers::Ollama::ChatCompletions,
        "system_one"       => CrystalLLM::Providers::Ollama::SystemOne,
        "responses"        => CrystalLLM::Providers::Ollama::Responses,
      })
      CrystalLLM::Providers::Ollama.default_protocol.should eq("chat_completions")
    end

    it "is a local provider that requires its address" do
      CrystalLLM::Providers::Ollama.configuration_options.should eq(%w[ollama_api_base ollama_api_key])
      CrystalLLM::Providers::Ollama.configuration_requirements.should eq(%w[ollama_api_base])
      CrystalLLM::Providers::Ollama.local?.should be_true
      CrystalLLM::Providers::Ollama.remote?.should be_false
      expect_raises(CrystalLLM::ConfigurationError, /ollama_api_base/) do
        CrystalLLM::Providers::Ollama.new(CrystalLLM::Configuration.new)
      end
    end

    it "uses the configured address, which has no default" do
      provider.api_base.should eq(API_BASE)
      expect_raises(CrystalLLM::ConfigurationError,
        /ollama_api_base should look like http:\/\/localhost:11434\/v1 \(without \/chat\/completions\)/) do
        provider("http://localhost:11434/v1/chat/completions")
      end
    end
  end

  describe "multimodal embeddings" do
    it "puts text, image and audio in one input object" do
      image = CompatSpec.image
      sound = audio

      render_embedding("The logo", [image, sound]).should eq(JSON.parse(
        {model: "m", input: {text: "The logo", image: image.encoded, audio: sound.encoded}}.to_json))
      protocol.embedding_media?.should be_true
    end

    it "leaves out empty text" do
      image = CompatSpec.image

      render_embedding(nil, [image])["input"].should eq(JSON.parse({image: image.encoded}.to_json))
      render_embedding("", [image])["input"].should eq(JSON.parse({image: image.encoded}.to_json))
    end

    it "keeps plain text as it was" do
      render_embedding(%w[a b], dimensions: 8).should eq(JSON.parse(%({"model": "m", "input": ["a", "b"], "dimensions": 8})))
    end

    it "sends the dimensions and the provider options beside the input object" do
      payload = protocol.render_embedding_payload("Logo", model: "m", dimensions: 8, with: [CompatSpec.image],
        provider_options: json_hash(%({"truncate": true})))

      payload["dimensions"].should eq(8)
      payload["truncate"].should eq(true)
      payload["input"]["text"].should eq("Logo")
    end

    it "rejects what one input object cannot hold" do
      image = CompatSpec.image

      expect_raises(CrystalLLM::UnsupportedAttachmentError) { render_embedding(nil, [video]) }
      expect_raises(ArgumentError, /one image/) { render_embedding(nil, [image, image]) }
      expect_raises(ArgumentError, /one text at a time/) { render_embedding(%w[a b], [image]) }
    end
  end

  describe "#headers" do
    it "returns empty headers when no API key is configured" do
      provider.headers.should be_empty
    end

    it "returns Authorization header when API key is configured" do
      provider(key: "test-ollama-key").headers.should eq({"Authorization" => "Bearer test-ollama-key"})
    end
  end

  describe "model listing" do
    it "derives capabilities and modalities from what /api/show reports" do
      vision, text = parse_models(listing("llava:7b", "qwen3:8b"),
        {"llava:7b" => %w[completion vision], "qwen3:8b" => %w[completion tools thinking]})

      vision.capabilities.should eq(%w[streaming structured_output vision])
      vision.modalities.input.should eq(%w[text image])
      text.capabilities.should eq(%w[streaming structured_output function_calling reasoning])
      text.modalities.input.should eq(%w[text])
      text.supports?(:vision).should be_false
    end

    it "claims nothing beyond the server defaults when /api/show says nothing" do
      model = parse_models(listing("mystery:latest")).first

      model.capabilities.should eq(%w[streaming structured_output])
      model.modalities.input.should eq(%w[text])
      model.modalities.output.should eq(%w[text])
      model.family.should eq("ollama")
      model.provider.should eq("ollama")
    end

    it "reads embedding models as embedding models" do
      model = parse_models(listing("nomic-embed-text"), {"nomic-embed-text" => %w[embedding]}).first

      model.capabilities.should be_empty
      model.modalities.input.should eq(%w[text])
      model.modalities.output.should eq(%w[embeddings])
    end

    it "reads decision models as judgment models" do
      model = parse_models(listing("clef-flash:latest"), {"clef-flash:latest" => %w[decision]}).first

      model.type.should eq("judgment")
      model.capabilities.should eq(%w[judgment])
    end

    it "keeps when a model was created and who owns it" do
      response = CompatSpec.response({data: [{id: "qwen3", created: 1_754_352_000, owned_by: "library"}]})
      model = parse_models(response).first

      model.created_at.should eq(Time.unix(1_754_352_000))
      model.metadata["owned_by"].should eq("library")
      parse_models(CompatSpec.response({object: "list"})).should be_empty
    end

    it "asks /api/show about every listed model" do
      replies = {FakeLLM.json({data: [{id: "llava:7b"}]}), FakeLLM.json({capabilities: %w[completion vision]})}
      CompatSpec.with_server(*replies) do |base, requests|
        models = protocol(provider("#{base}/v1")).list_models

        requests.map { |request| {request.method, request.resource} }
          .should eq([{"GET", "/v1/models"}, {"POST", "/api/show"}])
        CompatSpec.body(requests.last).should eq(JSON.parse(%({"model": "llava:7b"})))
        models.first.supports?(:vision).should be_true
      end
    end

    it "survives a server that does not answer /api/show" do
      replies = {FakeLLM.json({data: [{id: "llava:7b"}]}), FakeLLM.error(400, "unknown model")}
      CompatSpec.with_server(*replies) do |base, _|
        CrystalLLM::Provider.register(:ollama, CrystalLLM::Providers::Ollama)
        log = capture_log do
          models = provider("#{base}/v1").list_models

          models.map(&.id).should eq(["llava:7b"])
          models.first.supports?(:vision).should be_false
        end

        log.should contain("Ollama did not report capabilities for llava:7b")
      end
    end
  end

  describe "manual compaction" do
    model = CompatSpec.model("qwen3", "ollama")

    it "compacts through the Responses protocol without changing the default chat route" do
      provider.protocol_for(model, request).should eq(CrystalLLM::Providers::Ollama::ChatCompletions)
      CrystalLLM::Providers::Ollama::Responses.new(provider, model).compaction_url.should eq("responses/compact")
    end

    it "sends remote images as data because /v1/responses rejects image URLs" do
      CompatSpec.with_server(FakeLLM::Reply.new(body: "png", content_type: "image/png")) do |base, _|
        image = CrystalLLM::Attachment.new("#{base}/ruby.png")

        part = CrystalLLM::Providers::Ollama::Responses.new(provider, model).render_image(image)

        part["type"].should eq("input_image")
        part["image_url"].as_s.should start_with("data:image/png;base64,")
      end
    end

    it "leaves Ollama Cloud without a Responses protocol" do
      CrystalLLM::Providers::OllamaCloud.protocols.has_key?("responses").should be_false
    end
  end

  describe "judgments" do
    model = CompatSpec.model("clef-flash", "ollama")

    it "routes judgments through System One and chats through Chat Completions" do
      CompatSpec.with_server(FakeLLM.json({model: "clef-flash", answers: {urgent: {type: "noul", noul: 0.2}}})) do |base, requests|
        judgment = provider("#{base}/v1").judge("Look", questions: JudgeSpec.questions(QUESTIONS), model: model)

        requests.first.resource.should eq("/v1/systemone")
        judgment["urgent"].as(CrystalLLM::Probability).probability.should eq(0.2)
      end
      provider.protocol_for(model, request).should eq(CrystalLLM::Providers::Ollama::ChatCompletions)
    end

    it "posts to systemone under the OpenAI-compatible base" do
      CrystalLLM::Providers::Ollama::SystemOne.new(provider, model).judgment_url.should eq("systemone")
    end

    it "sends images as base64 alongside the state" do
      image = CompatSpec.image
      payload = CrystalLLM::Providers::Ollama::SystemOne.new(provider, model)
        .render_judgment_payload("Look", questions: JudgeSpec.questions(QUESTIONS), model: "clef-flash", with: [image])

      payload["state"].should eq("Look")
      payload["images"].should eq(JSON.parse([image.encoded].to_json))
      payload["questions"]["urgent"].should eq(JSON.parse(%({"type": "noul", "instructions": "Urgent?"})))
    end

    it "leaves images out when there are none" do
      payload = CrystalLLM::Providers::Ollama::SystemOne.new(provider, model)
        .render_judgment_payload("Help", questions: JudgeSpec.questions(QUESTIONS), model: "clef-flash")

      payload.has_key?("images").should be_false
    end

    it "rejects attachments that are not images" do
      text = CrystalLLM::Attachment.new(IO::Memory.new("notes"), filename: "notes.txt")

      expect_raises(CrystalLLM::UnsupportedAttachmentError) do
        CrystalLLM::Providers::Ollama::SystemOne.new(provider, model)
          .render_judgment_payload("Help", questions: JudgeSpec.questions(QUESTIONS), model: "clef-flash", with: [text])
      end
    end
  end

  describe "speech" do
    it "leaves the voice to the model, because Ollama answers alloy with a 400" do
      payload = protocol.render_speech_payload("Hello", model: "phonon", voice: nil, format: nil)

      payload.should eq(json_hash(%({"model": "phonon", "input": "Hello"})))
    end

    it "sends the voice and format it is given" do
      payload = protocol.render_speech_payload("Hello", model: "phonon", voice: "Zoey", format: "pcm",
        provider_options: json_hash(%({"speed": 1.5})))

      payload.should eq(json_hash(
        %({"model": "phonon", "input": "Hello", "voice": "Zoey", "response_format": "pcm", "speed": 1.5})))
    end

    it "labels the default answer as the WAV it is" do
      speech = protocol.parse_speech_response(CompatSpec.response("RIFF"), model: "phonon", voice: nil, format: nil)

      speech.voice.should eq("default")
      speech.format.should eq("wav")
      speech.mime_type.should eq("audio/wav")
      String.new(speech.to_blob).should eq("RIFF")
    end

    it "raises what Ollama answers to a voice the model lacks" do
      rejected = FakeLLM.json({error: {message: %(voice "alloy" not found; available voices: Alfie, Azgorath, Bryony),
                                       type: "invalid_request_error", param: nil, code: nil}}, status: 400)
      CompatSpec.with_server(rejected) do |base, _|
        configure(base)

        expect_raises(CrystalLLM::BadRequestError, /voice "alloy" not found/) do
          CrystalLLM.speak("Hello", model: "phonon", provider: :ollama, voice: "alloy", assume_model_exists: true)
        end
      end
    end
  end

  describe "operations a local server serves" do
    it "embeds through /v1/embeddings" do
      CompatSpec.with_server(FakeLLM.json({model: "nomic-embed-text", data: [{embedding: [0.1, 0.2]}]})) do |base, requests|
        configure(base)

        CrystalLLM.embed("Hello", model: "nomic-embed-text", provider: :ollama, assume_model_exists: true)
          .vectors.should eq([0.1, 0.2])
        requests.first.resource.should eq("/v1/embeddings")
      end
    end

    it "speaks through /v1/audio/speech" do
      CompatSpec.with_server(FakeLLM::Reply.new(body: "RIFF", content_type: "audio/wav")) do |base, requests|
        configure(base)

        speech = CrystalLLM.speak("Hello", model: "phonon", provider: :ollama, assume_model_exists: true)

        String.new(speech.to_blob).should eq("RIFF")
        speech.tokens.characters.should eq(5)
        requests.first.resource.should eq("/v1/audio/speech")
        CompatSpec.body(requests.first).should eq(JSON.parse(%({"model": "phonon", "input": "Hello"})))
      end
    end

    it "transcribes through /v1/audio/transcriptions" do
      CompatSpec.with_server(FakeLLM.json({text: "Hello"})) do |base, requests|
        configure(base)

        CrystalLLM.transcribe(audio, model: "gemma4", provider: :ollama, assume_model_exists: true)
          .text.should eq("Hello")
        requests.first.resource.should eq("/v1/audio/transcriptions")
      end
    end
  end
end
