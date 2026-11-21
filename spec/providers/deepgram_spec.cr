# ported from spec/ruby_llm/providers/deepgram_spec.rb @ ruby_llm 2.2.3. Requests
# go to a local server; the live examples are not ported.

require "../protocols/deepgram_helper"

private LISTEN = FakeLLM.json({metadata: {duration: 2.5},
                               results:  {channels: [{alternatives: [{transcript: "Ruby."}]}]}})

private THINK = FakeLLM.json({id: "chatcmpl-1", object: "chat.completion", model: "think-fast",
                              choices: [{index: 0, message: {role: "assistant", content: "Hi"}, finish_reason: "stop"}],
                              usage: {prompt_tokens: 12, completion_tokens: 3, total_tokens: 15,
                                      prompt_tokens_details: {cached_tokens: 5}}})

private def think_model : CrystalLLM::Model
  DeepgramSpec.model("think-fast")
end

# Completes *messages* on the Think endpoint of a provider pointed at *base*.
private def think(base : String, messages : Array(CrystalLLM::Message) = [FakeLLM.user("Hello")], *,
                  thinking : CrystalLLM::Thinking::Config? = nil,
                  caching : CrystalLLM::Protocol::Caching = nil) : CrystalLLM::Message
  DeepgramSpec.provider(DeepgramSpec.config(base)).complete(messages, tools: FakeLLM.tools, temperature: nil,
    model: think_model, thinking: thinking, caching: caching)
end

describe CrystalLLM::Providers::Deepgram do
  describe "#api_base" do
    it "talks to the Deepgram API" do
      DeepgramSpec.provider.api_base.should eq("https://api.deepgram.com")
    end

    it "honors a configured base" do
      DeepgramSpec.provider(DeepgramSpec.config("https://deepgram.example.com")).api_base
        .should eq("https://deepgram.example.com")
    end
  end

  describe "#headers" do
    it "authenticates with a Token authorization header" do
      DeepgramSpec.provider.headers.should eq({"Authorization" => "Token deepgram-key"})
    end
  end

  describe "#parse_error" do
    it "reads the err_msg Deepgram reports" do
      response = AudioSpec.response({err_code: "INVALID_AUTH", err_msg: "Invalid credentials.", request_id: "uuid"})

      DeepgramSpec.provider.parse_error(response).should eq("Invalid credentials.")
    end

    it "falls back to the generic parser" do
      DeepgramSpec.provider.parse_error(AudioSpec.response({message: "Bad request"})).should eq("Bad request")
    end
  end

  describe "registration" do
    it "registers the Deepgram and Chat Completions protocols and its options" do
      CrystalLLM::Providers::Deepgram.protocols.should eq({
        "deepgram"         => CrystalLLM::Protocols::Deepgram.as(CrystalLLM::Protocol.class),
        "chat_completions" => CrystalLLM::Providers::Deepgram::ChatCompletions.as(CrystalLLM::Protocol.class),
      })
      CrystalLLM::Providers::Deepgram.configuration_options.should eq(%w[deepgram_api_key deepgram_api_base])
      CrystalLLM::Providers::Deepgram.configuration_requirements.should eq(%w[deepgram_api_key])
    end
  end

  describe "the transcription requests it sends" do
    it "uploads a local file as raw audio bytes under its own content type" do
      AudioSpec.with_base(LISTEN) do |base, requests|
        DeepgramSpec.register(base)
        AudioSpec.with_file do |path|
          CrystalLLM.transcribe(path, model: "nova-3", provider: :deepgram)
        end

        requests.first.resource.should start_with("/v1/listen?")
        requests.first.headers["Content-Type"].should eq("audio/wav")
        requests.first.body.to_slice.should eq(AudioSpec.wav)
      end
    end

    it "posts the bytes of audio given as an attachment" do
      AudioSpec.with_base(LISTEN) do |base, requests|
        DeepgramSpec.register(base)
        CrystalLLM.transcribe(AudioSpec.attachment(filename: "meeting.wav"), model: "nova-3", provider: :deepgram)

        requests.first.body.to_slice.should eq(AudioSpec.wav)
      end
    end

    it "hands a remote url to Deepgram as JSON rather than downloading it" do
      AudioSpec.with_base(LISTEN) do |base, requests|
        DeepgramSpec.register(base)
        CrystalLLM.transcribe("https://dpgr.am/spacewalk.wav", model: "nova-3", provider: :deepgram)

        requests.size.should eq(1)
        requests.first.headers["Content-Type"].should start_with("application/json")
        JSON.parse(requests.first.body).should eq(JSON.parse(%({"url": "https://dpgr.am/spacewalk.wav"})))
      end
    end

    it "carries the transcription options in the query string" do
      AudioSpec.with_base(LISTEN) do |base, requests|
        DeepgramSpec.register(base)
        AudioSpec.with_file do |path|
          CrystalLLM.transcribe(path, model: "nova-3", provider: :deepgram, language: "en",
            speaker_names: [] of String)
        end

        AudioSpec.query(requests.first.resource).to_h.should eq({
          "model" => "nova-3-general", "language" => "en", "smart_format" => "true", "utterances" => "true",
          "diarize_model" => "latest",
        })
      end
    end

    it "carries the prompt in the query string as a key term" do
      AudioSpec.with_base(LISTEN) do |base, requests|
        DeepgramSpec.register(base)
        AudioSpec.with_file do |path|
          CrystalLLM.transcribe(path, model: "nova-3", provider: :deepgram, prompt: "CrystalLLM")
        end

        AudioSpec.query(requests.first.resource).to_h.should eq({
          "model" => "nova-3-general", "smart_format" => "true", "utterances" => "true", "keyterm" => "CrystalLLM",
        })
      end
    end
  end

  describe "the speech requests it sends" do
    it "speaks the text through the query-configured model and encoding" do
      reply = FakeLLM::Reply.new(body: "audio bytes", content_type: "audio/wav")
      AudioSpec.with_base(reply) do |base, requests|
        DeepgramSpec.register(base)
        speech = CrystalLLM.speak("Ship it.", model: "aura-2-thalia-en", provider: :deepgram, voice: "zeus",
          format: "wav")

        requests.first.resource.should start_with("/v1/speak?")
        AudioSpec.query(requests.first.resource)
          .should eq([{"model", "aura-2-zeus-en"}, {"encoding", "linear16"}, {"container", "wav"}])
        JSON.parse(requests.first.body).should eq(JSON.parse(%({"text": "Ship it."})))
        speech.to_blob.should eq("audio bytes".to_slice)
      end
    end
  end

  describe "chat on the Think endpoint" do
    it "posts to the Think host with Token authentication" do
      DeepgramSpec.provider.think_url.should eq("https://agent.deepgram.com/v1/think")

      AudioSpec.with_base(THINK) do |base, requests|
        think(base)

        requests.first.resource.should eq("/v1/think")
        requests.first.headers["Authorization"].should eq("Token deepgram-key")
      end
    end

    it "sends a configured base the Think path too" do
      DeepgramSpec.provider(DeepgramSpec.config("https://deepgram.example.com/")).think_url
        .should eq("https://deepgram.example.com/v1/think")
    end

    it "refuses a base that already ends in the Think path" do
      expect_raises(CrystalLLM::ConfigurationError, /without \/v1\/think/) do
        DeepgramSpec.provider(DeepgramSpec.config("https://deepgram.example.com/v1/think")).api_base
      end
    end

    it "sends instructions as a system message" do
      AudioSpec.with_base(THINK) do |base, requests|
        think(base, [CrystalLLM::Message.new(role: "system", content: "Be brief."), FakeLLM.user("Hello")])

        JSON.parse(requests.first.body)["messages"][0]
          .should eq(JSON.parse(%({"role": "system", "content": "Be brief."})))
      end
    end

    it "sends no prompt cache fields, which the endpoint would reject" do
      AudioSpec.with_base(THINK) do |base, requests|
        think(base, caching: AudioSpec.options(%({"key": "bakery"})))

        keys = JSON.parse(requests.first.body).as_h.keys
        keys.should_not contain("prompt_cache_key")
        keys.should_not contain("prompt_cache_options")
      end
    end

    it "bills cached tokens as cache reads" do
      AudioSpec.with_base(THINK) do |base, _requests|
        think(base).tokens.cache_read.should eq(5)
      end
    end

    it "keeps speech and transcription on the Deepgram protocol, and chat on Chat Completions" do
      provider = DeepgramSpec.provider
      model = DeepgramSpec.model("nova-3")

      provider.protocol_for(model, CrystalLLM::Provider::Request.new(operation: "transcribe"))
        .should eq(CrystalLLM::Protocols::Deepgram)
      provider.protocol_for(model, CrystalLLM::Provider::Request.new(operation: "speak"))
        .should eq(CrystalLLM::Protocols::Deepgram)
      provider.protocol_for(think_model, CrystalLLM::Provider::Request.new)
        .should eq(CrystalLLM::Providers::Deepgram::ChatCompletions)
    end

    it "carries instructions, caching, and thinking from a chat" do
      AudioSpec.with_base(THINK) do |base, requests|
        DeepgramSpec.register(base)

        response = CrystalLLM.chat(model: "think-fast", provider: :deepgram, assume_model_exists: true)
          .with_instructions("Be brief.").with_caching(key: "bakery").with_thinking(effort: :low).ask("Hello")

        body = JSON.parse(requests.first.body)
        requests.first.resource.should eq("/v1/think")
        body["messages"][0].should eq(JSON.parse(%({"role": "system", "content": "Be brief."})))
        body.as_h.has_key?("prompt_cache_key").should be_false
        body.as_h.has_key?("prompt_cache_options").should be_false
        body["reasoning_effort"].should eq("low")
        response.tokens.cache_read.should eq(5)
      end
    end

    it "sends a thinking effort as reasoning_effort" do
      AudioSpec.with_base(THINK) do |base, requests|
        think(base, thinking: CrystalLLM::Thinking::Config.new(effort: :low))

        JSON.parse(requests.first.body)["reasoning_effort"].should eq("low")
      end
    end
  end

  describe "operations Deepgram has no endpoint for" do
    it "refuses to embed" do
      DeepgramSpec.register("http://127.0.0.1:9")

      expect_raises(CrystalLLM::Error, "Deepgram doesn't support embeddings") do
        CrystalLLM.embed("Hello", model: "nova-3", provider: :deepgram)
      end
    end

    it "refuses to paint" do
      DeepgramSpec.register("http://127.0.0.1:9")

      expect_raises(CrystalLLM::Error, "Deepgram doesn't support image generation") do
        CrystalLLM.paint("A ruby", model: "nova-3", provider: :deepgram)
      end
    end

    it "has no chat model to fall back on" do
      DeepgramSpec.register("http://127.0.0.1:9")

      expect_raises(CrystalLLM::ModelNotFoundError) { CrystalLLM.chat(provider: :deepgram) }
    end
  end
end
