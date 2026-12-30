# ported from spec/ruby_llm/providers/azure/chat_completions_operations_spec.rb @ ruby_llm 2.3.0
#
# ruby_llm stubs the contoso hosts; here the requests go to a local server
# whose base stands in for the resource.
require "base64"
require "../../spec_helper"
require "../../support/azure_provider"

private IMAGE_MODEL         = "gpt-image-2"
private SPEECH_MODEL        = "gpt-4o-mini-tts"
private TRANSCRIPTION_MODEL = "gpt-4o-mini-transcribe"

private def protocol(api_base : String = "https://contoso.services.ai.azure.com") : AzureSpec::ChatCompletions
  AzureSpec.chat_completions(api_base, api_key: "test-key")
end

private def image : CrystalLLM::Attachment
  CrystalLLM::Attachment.new(AzureSpec.image_path)
end

# The bases ruby_llm checks, as a path after the host, with the base the
# media endpoints resolve under and the api-version they name.
private BASES = {
  ""                                                                          => {"/openai/v1", "preview"},
  "/openai/v1"                                                                => {"/openai/v1", "preview"},
  "/openai/v1/?api-version=preview"                                           => {"/openai/v1", "preview"},
  "/openai/deployments/media"                                                 => {"/openai/deployments/media", "2025-04-01-preview"},
  "/openai/deployments/media?api-version=2024-10-21"                          => {"/openai/deployments/media", "2024-10-21"},
  "/openai/deployments/media/chat/completions?api-version=2025-04-01-preview" => {"/openai/deployments/media", "2025-04-01-preview"},
}

describe CrystalLLM::Providers::Azure::ChatCompletions do
  before_each { CrystalLLM::Provider.register(:azure, CrystalLLM::Providers::Azure) }

  BASES.each do |path, (root, version)|
    context "with https://contoso.openai.azure.com#{path}" do
      it "resolves image generation, image edits, speech and transcription endpoints" do
        host = path.empty? ? "https://contoso.services.ai.azure.com" : "https://contoso.openai.azure.com"
        protocol = protocol("#{host}#{path}")

        protocol.images_url.should eq("#{host}#{root}/images/generations?api-version=#{version}")
        protocol.images_url(with: [image]).should eq("#{host}#{root}/images/edits?api-version=#{version}")
        protocol.speech_url(model: SPEECH_MODEL).should eq("#{host}#{root}/audio/speech?api-version=#{version}")
        protocol.transcription_url.should eq("#{host}#{root}/audio/transcriptions?api-version=#{version}")
      end

      it "posts to the resolved URL without duplicating base paths or API versions" do
        reply = FakeLLM::Reply.new(body: "audio bytes", content_type: "audio/mpeg")
        AzureSpec.with_server(reply) do |base, requests|
          AzureSpec.configure("#{base}#{path}")

          result = CrystalLLM.speak("Hello", model: SPEECH_MODEL, provider: :azure, format: "mp3")

          requests.size.should eq(1)
          requests.first.resource.should eq("#{root}/audio/speech?api-version=#{version}")
          JSON.parse(requests.first.body).should eq(
            AzureSpec.json({model: SPEECH_MODEL, input: "Hello", voice: "alloy", response_format: "mp3"}))
          String.new(result.data).should eq("audio bytes")
        end
      end
    end
  end

  it "generates images through the public API from a resource base" do
    reply = FakeLLM.json({data: [{b64_json: Base64.strict_encode("image bytes")}]})
    AzureSpec.with_server(reply) do |base, requests|
      AzureSpec.configure(base)

      result = CrystalLLM.paint("A ruby", model: IMAGE_MODEL, provider: :azure, size: "1024x1024",
        provider_options: {quality: "low"})

      requests.size.should eq(1)
      requests.first.resource.should eq("/openai/v1/images/generations?api-version=preview")
      requests.first.headers["api-key"].should eq("test-key")
      JSON.parse(requests.first.body).should eq(
        AzureSpec.json({model: IMAGE_MODEL, prompt: "A ruby", n: 1, size: "1024x1024", quality: "low"}))
      result.should be_a(CrystalLLM::Image)
      result.data.should eq(Base64.strict_encode("image bytes"))
    end
  end

  it "edits GPT images as multipart uploads with size, count and mask" do
    payload = protocol.render_image_payload("Make it green", model: IMAGE_MODEL, size: "1024x1536", count: 2,
      with: [image], mask: image).as(CrystalLLM::Transport::Multipart::Form)

    payload["model"].should eq(IMAGE_MODEL)
    payload["prompt"].should eq("Make it green")
    payload["n"].should eq(2)
    payload["size"].should eq("1024x1536")
    payload["image"].should be_a(CrystalLLM::Transport::Multipart::FilePart)
    payload["mask"].should be_a(CrystalLLM::Transport::Multipart::FilePart)
    payload.has_key?("images").should be_false
  end

  it "keeps image and audio dialects when Responses is selected" do
    api_base = "https://contoso.services.ai.azure.com"
    responses = AzureSpec::Responses.new(AzureSpec.provider(api_base, api_key: "test-key"))
    payload = responses.probe_render_image_payload("Make it green", model: IMAGE_MODEL, size: "1024x1024",
      with: [image]).as(CrystalLLM::Transport::Multipart::Form)

    responses.images_url(with: [image]).should eq("#{api_base}/openai/v1/images/edits?api-version=preview")
    responses.speech_url(model: SPEECH_MODEL).should eq("#{api_base}/openai/v1/audio/speech?api-version=preview")
    responses.transcription_url.should eq("#{api_base}/openai/v1/audio/transcriptions?api-version=preview")
    payload["image"].should be_a(CrystalLLM::Transport::Multipart::FilePart)
  end

  it "preserves explicit image options and custom deployment names" do
    payload = protocol.render_image_payload("Make it green", model: "production-images", size: "1024x1024",
      with: [image, image], provider_options: AzureSpec.json({size: "1536x1024", n: 3}).as_h)
      .as(CrystalLLM::Transport::Multipart::Form)

    payload["model"].should eq("production-images")
    payload["size"].should eq("1536x1024")
    payload["n"].should eq(3)
    parts = payload["image"].as(Array(CrystalLLM::Transport::Multipart::Value))
    parts.size.should eq(2)
    parts.all?(CrystalLLM::Transport::Multipart::FilePart).should be_true
  end

  it "sends a multipart edit through the public API" do
    reply = FakeLLM.json({data: [{b64_json: Base64.strict_encode("edited bytes")}]})
    AzureSpec.with_server(reply) do |base, requests|
      AzureSpec.configure(base)

      result = CrystalLLM.paint("Make it green", model: IMAGE_MODEL, provider: :azure, with: AzureSpec.image_path,
        size: "1024x1024")

      requests.size.should eq(1)
      requests.first.resource.should eq("/openai/v1/images/edits?api-version=preview")
      requests.first.headers["Content-Type"].should start_with("multipart/form-data")
      requests.first.body.should contain(%(name="image"; filename="ruby.png"))
      requests.first.body.should contain(%(name="size"\r\n\r\n1024x1024))
      result.should be_a(CrystalLLM::Image)
    end
  end

  it "synthesizes speech through the public API" do
    reply = FakeLLM::Reply.new(body: "audio bytes", content_type: "audio/wav")
    AzureSpec.with_server(reply) do |base, requests|
      AzureSpec.configure(base)

      result = CrystalLLM.speak("Hello Ruby", model: SPEECH_MODEL, provider: :azure, format: "wav")

      requests.size.should eq(1)
      requests.first.resource.should eq("/openai/v1/audio/speech?api-version=preview")
      JSON.parse(requests.first.body).should eq(
        AzureSpec.json({model: SPEECH_MODEL, input: "Hello Ruby", voice: "alloy", response_format: "wav"}))
      String.new(result.data).should eq("audio bytes")
      result.format.should eq("wav")
    end
  end

  it "transcribes audio through the public API" do
    reply = FakeLLM.json({text: "Ruby is a language.", usage: {input_tokens: 12, output_tokens: 5}})
    AzureSpec.with_server(reply) do |base, requests|
      AzureSpec.configure(base)
      AudioSpec.with_file do |audio_path|
        result = CrystalLLM.transcribe(audio_path, model: TRANSCRIPTION_MODEL, provider: :azure, language: "en",
          prompt: "Ruby")

        requests.size.should eq(1)
        requests.first.resource.should eq("/openai/v1/audio/transcriptions?api-version=preview")
        requests.first.body.should contain(%(name="file"; filename="ruby.wav"))
        requests.first.body.should contain(%(name="language"\r\n\r\nen))
        requests.first.body.should contain(%(name="prompt"\r\n\r\nRuby))
        result.text.should eq("Ruby is a language.")
        result.tokens.input.should eq(12)
      end
    end
  end

  it "preserves diarized segments for a custom deployment" do
    reply = FakeLLM.json({text: "Hello", segments: [{text: "Hello", speaker: "A", start: 0, end: 1}]})
    AzureSpec.with_server(reply) do |base, requests|
      AzureSpec.configure(base)
      AudioSpec.with_file do |audio_path|
        result = CrystalLLM.transcribe(audio_path, model: "meeting-transcriber", provider: :azure,
          format: "diarized_json")

        requests.size.should eq(1)
        requests.first.body.should contain(%(name="response_format"\r\n\r\ndiarized_json))
        segment = result.segments.not_nil!.first.to_h
        segment["speaker"].should eq("A")
        segment["text"].should eq("Hello")
      end
    end
  end

  it "raises when a transcription stream ends before its final event" do
    event = {type: "transcript.text.delta", delta: "Hello"}
    reply = FakeLLM::Reply.new(body: "data: #{event.to_json}\n\n", content_type: "text/event-stream")
    AzureSpec.with_server(reply) do |base, _requests|
      AzureSpec.configure(base)
      AudioSpec.with_file do |audio_path|
        expect_raises(CrystalLLM::ConnectionError, /ended before completion/) do
          CrystalLLM.transcribe(audio_path, model: TRANSCRIPTION_MODEL, provider: :azure) { }
        end
      end
    end
  end

  it "streams prerecorded audio through the Azure transcription endpoint" do
    events = [{type: "transcript.text.delta", delta: "Hello"},
              {type: "transcript.text.done", text: "Hello", usage: {input_tokens: 12, output_tokens: 1}}]
    reply = FakeLLM::Reply.new(body: events.join { |event| "data: #{event.to_json}\n\n" },
      content_type: "text/event-stream")
    AzureSpec.with_server(reply) do |base, requests|
      AzureSpec.configure(base)
      AudioSpec.with_file do |audio_path|
        chunks = [] of CrystalLLM::TranscriptionChunk

        result = CrystalLLM.transcribe(audio_path, model: TRANSCRIPTION_MODEL, provider: :azure) { |chunk| chunks << chunk }

        requests.size.should eq(1)
        requests.first.resource.should eq("/openai/v1/audio/transcriptions?api-version=preview")
        requests.first.body.should contain(%(name="stream"\r\n\r\ntrue))
        chunks.first.delta.should eq("Hello")
        result.text.should eq("Hello")
        result.tokens.input.should eq(12)
      end
    end
  end

  it "says Azure has no moderation instead of calling a route Foundry does not serve" do
    AzureSpec.with_server(FakeLLM.json({results: [] of String})) do |base, requests|
      AzureSpec.configure(base)

      expect_raises(CrystalLLM::Error, /doesn't support moderation/) do
        CrystalLLM.moderate("Hello", model: "omni-moderation-latest", provider: :azure, assume_model_exists: true)
      end
      requests.should be_empty
    end
  end

  it "says Azure has no moderation on the Responses protocol too" do
    AzureSpec.with_server(FakeLLM.json({results: [] of String})) do |base, requests|
      AzureSpec.configure(base, protocol: "responses")

      expect_raises(CrystalLLM::Error, /doesn't support moderation/) do
        CrystalLLM.moderate("Hello", model: "omni-moderation-latest", provider: :azure, assume_model_exists: true)
      end
      requests.should be_empty
    end
  end
end
