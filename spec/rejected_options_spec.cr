# ported from spec/ruby_llm/rejected_options_spec.rb @ ruby_llm 2.3.0
#
# The options a wire format cannot carry. An option it does carry is checked
# on the protocol the provider routes the request to, where ruby_llm stubs
# that protocol's request.

require "./spec_helper"
require "./support/fake_provider"

private alias Providers = CrystalLLM::Providers

private DOCUMENT = File.join(__DIR__, "fixtures", "ruby.txt")

# A provider with the least its configuration requires, against no server.
private def provider(provider_class : CrystalLLM::Provider.class) : CrystalLLM::Provider
  config = CrystalLLM::Configuration.new
  {% for name in %w[anthropic gemini openrouter openai azure deepseek mistral xai elevenlabs cohere bedrock deepgram] %}
    config.{{ name.id }}_api_key = "test"
    config.{{ name.id }}_api_base = "http://127.0.0.1:9"
  {% end %}
  config.bedrock_region = "us-east-1"
  config.bedrock_secret_key = "test"
  config.vertexai_project_id = "test"
  config.vertexai_location = "global"
  config.vertexai_api_base = "http://127.0.0.1:9"
  provider_class.new(config)
end

private def model(id : String) : CrystalLLM::Model
  CrystalLLM::Model.default(id, "test")
end

private def audio : CrystalLLM::Attachment
  CrystalLLM::Attachment.new(IO::Memory.new("audio bytes"), filename: "ruby.wav")
end

private def protocol_for(provider : CrystalLLM::Provider, model_id : String, operation : String) : CrystalLLM::Protocol
  request = CrystalLLM::Provider::Request.new(operation: operation)
  provider.protocol_for(model(model_id), request).new(provider, model(model_id))
end

# Spec-only: the private options of an internal upload.
class CrystalLLM::Protocol
  def spec_provider_file_upload_options(attachment : CrystalLLM::Attachment) : Payload
    provider_file_upload_options(attachment)
  end
end

describe "options a wire format cannot carry" do
  {% for row in [
                  {Providers::Anthropic, {purpose: "a", uri: "x://a"}},
                  {Providers::Gemini, {purpose: "a", expires_in: 60, uri: "x://a"}},
                  {Providers::OpenRouter, {purpose: "a", expires_in: 60, uri: "x://a"}},
                  {Providers::OpenAI, {uri: "x://a"}},
                  {Providers::Azure, {uri: "x://a"}},
                  {Providers::DeepSeek, {uri: "x://a"}},
                  {Providers::Mistral, {uri: "x://a"}},
                  {Providers::XAI, {uri: "x://a"}},
                  {Providers::ElevenLabs, {purpose: "a", expires_in: 60, uri: "x://a"}},
                  {Providers::Cohere, {expires_in: 60, uri: "x://a"}},
                  {Providers::Bedrock, {purpose: "a", expires_in: 60}},
                  {Providers::VertexAI, {purpose: "a", expires_in: 60}},
                ] %}
    {% for name, value in row[1] %}
      it "raises for {{ name.id }} on a {{ row[0].id }} upload" do
        expect_raises(ArgumentError, /upload does not accept {{ name.id }}/) do
          provider({{ row[0] }}).upload_file(DOCUMENT, {{ name.id }}: {{ value }}{% if row[0].stringify.ends_with?("Cohere") && name == "expires_in" %}, purpose: "embed-input"{% end %})
        end
      end
    {% end %}
  {% end %}

  {% for row in [
                  {Providers::Cohere, "cohere-transcribe-03-2026", "format", %("json")},
                  {Providers::Cohere, "cohere-transcribe-03-2026", "prompt", %("a")},
                  {Providers::Cohere, "cohere-transcribe-03-2026", "speaker_names", "[] of String"},
                  {Providers::Cohere, "cohere-transcribe-03-2026", "speaker_references", %(["a.wav"])},
                  {Providers::Deepgram, "nova-3-general", "format", %("json")},
                  {Providers::Deepgram, "nova-3-general", "temperature", "0.1"},
                  {Providers::Deepgram, "nova-3-general", "speaker_references", %(["a.wav"])},
                  {Providers::ElevenLabs, "scribe_v2", "prompt", %("a")},
                  {Providers::ElevenLabs, "scribe_v2", "speaker_references", %(["a.wav"])},
                  {Providers::Gemini, "gemini-2.5-flash", "speaker_names", %(["Ana"])},
                  {Providers::Gemini, "gemini-2.5-flash", "speaker_references", %(["a.wav"])},
                  {Providers::Mistral, "voxtral-mini-latest", "format", %("json")},
                  {Providers::Mistral, "voxtral-mini-latest", "speaker_references", %(["a.wav"])},
                  {Providers::XAI, "grok-stt", "format", %("json")},
                  {Providers::XAI, "grok-stt", "temperature", "0.1"},
                  {Providers::XAI, "grok-stt", "prompt", %("a")},
                  {Providers::XAI, "grok-stt", "speaker_references", %(["a.wav"])},
                ] %}
    it "raises for {{ row[2].id }} on {{ row[0].id }} transcription" do
      expect_raises(ArgumentError, /transcribe does not accept {{ row[2].id }}/) do
        provider({{ row[0] }}).transcribe(audio, model: model({{ row[1] }}), language: nil, {{ row[2].id }}: {{ row[3].id }})
      end
    end
  {% end %}

  {
    {Providers::XAI, "grok-stt"},
    {Providers::Mistral, "voxtral-mini-latest"},
    {Providers::Deepgram, "nova-3-general"},
    {Providers::VertexAI, "gemini-3.5-transcribe-preview"},
    {Providers::Gemini, "gemini-3.5-transcribe"},
  }.each do |(provider_class, id)|
    it "raises for names that have no effect on #{provider_class.display_name} #{id}" do
      expect_raises(ArgumentError, /transcribe does not accept named_speakers/) do
        provider(provider_class).transcribe(audio, model: model(id), language: nil, speaker_names: ["Ana"])
      end
    end

    it "accepts empty speaker_names on #{provider_class.display_name} #{id}" do
      rejected = protocol_for(provider(provider_class), id, "transcribe").rejected_options("transcribe")

      rejected.should contain("named_speakers")
      rejected.should_not contain("speaker_names")
    end
  end

  it "keeps the speaker count from names on ElevenLabs" do
    rejected = protocol_for(provider(Providers::ElevenLabs), "scribe_v2", "transcribe").rejected_options("transcribe")

    (rejected & %w[speaker_names named_speakers]).should be_empty
  end

  {% for row in [
                  {Providers::OpenAI, "text-embedding-3-small", "task_type"},
                  {Providers::OpenAI, "text-embedding-3-small", "title"},
                  {Providers::Mistral, "mistral-embed", "task_type"},
                  {Providers::OpenRouter, "openai/text-embedding-3-small", "title"},
                  {Providers::Cohere, "embed-v4.0", "title"},
                  {Providers::Bedrock, "amazon.titan-embed-text-v2:0", "task_type"},
                  {Providers::Bedrock, "amazon.titan-embed-text-v2:0", "title"},
                  {Providers::Bedrock, "amazon.nova-2-multimodal-embeddings-v1:0", "title"},
                  {Providers::Bedrock, "us.cohere.embed-v4:0", "title"},
                ] %}
    it "raises for {{ row[2].id }} on {{ row[0].id }} {{ row[1].id }} embeddings" do
      expect_raises(ArgumentError, /embed does not accept {{ row[2].id }}/) do
        provider({{ row[0] }}).embed("a", model: model({{ row[1] }}), dimensions: nil, {{ row[2].id }}: "a")
      end
    end
  {% end %}

  {
    {Providers::Bedrock, "stability.sd3-5-large-v1:0"},
    {Providers::ElevenLabs, "gemini-3.1-flash-lite-image"},
    {Providers::OpenRouter, "google/gemini-3.1-flash-lite-image"},
  }.each do |(provider_class, id)|
    it "raises for several images on #{provider_class.display_name}" do
      expect_raises(ArgumentError, /paint does not accept count/) do
        provider(provider_class).paint("a cat", model: model(id), size: nil, count: 2)
      end
    end
  end

  # The request itself is refused by the closed port, past the options.
  it "lets count: 1 through, because that is the one image the provider returns" do
    config = CrystalLLM::Configuration.new
    config.bedrock_api_base = "http://127.0.0.1:#{TransportSpec.closed_port}"
    config.bedrock_region = "us-east-1"
    config.bedrock_api_key = "test"
    config.bedrock_secret_key = "test"
    config.max_retries = 0

    expect_raises(CrystalLLM::ConnectionError) do
      Providers::Bedrock.new(config).paint("a cat", model: model("stability.sd3-5-large-v1:0"), size: nil, count: 1)
    end
  end

  it "keeps options on the protocols that carry them" do
    CrystalLLM::Protocols::Gemini.new(provider(Providers::Gemini)).rejected_options("embed").should be_empty
    CrystalLLM::Protocols::ChatCompletions.new(provider(Providers::OpenAI)).rejected_options("transcribe").should be_empty
  end

  describe "Gemini speech" do
    it "raises for a format other than the PCM it returns" do
      protocol = CrystalLLM::Protocols::Gemini.new(provider(Providers::Gemini))

      expect_raises(ArgumentError, /returns PCM audio/) do
        protocol.render_speech_payload("hi", model: "a", voice: nil, format: "mp3")
      end
    end

    it "accepts pcm" do
      protocol = CrystalLLM::Protocols::Gemini.new(provider(Providers::Gemini))

      protocol.render_speech_payload("hi", model: "a", voice: nil, format: "pcm").should_not be_empty
    end
  end

  describe "content_type: on upload" do
    it "names the multipart file part" do
      handler = ->(context : HTTP::Server::Context, _count : Int32) do
        TransportSpec.json(context, 200, %({"id": "file_1", "filename": "ruby.txt"}))
      end
      TransportSpec.with_server(handler) do |base, requests|
        CrystalLLM::Provider.register(:anthropic, Providers::Anthropic)
        context = CrystalLLM.context do |config|
          config.anthropic_api_key = "test"
          config.anthropic_api_base = base
        end

        context.upload(DOCUMENT, provider: :anthropic, content_type: "application/x-custom")

        requests.first.resource.should eq("/v1/files")
        requests.first.body.should contain("Content-Type: application/x-custom")
      end
    end

    it "names the Gemini upload" do
      handler = ->(context : HTTP::Server::Context, count : Int32) do
        if count == 1
          port = context.request.headers["Host"].split(':').last
          TransportSpec.json(context, 200, "{}", {"X-Goog-Upload-URL" => "http://127.0.0.1:#{port}/upload/1"})
        else
          TransportSpec.json(context, 200, %({"file": {"name": "files/1", "state": "ACTIVE"}}))
        end
      end
      TransportSpec.with_server(handler) do |base, requests|
        CrystalLLM::Provider.register(:gemini, Providers::Gemini)
        context = CrystalLLM.context do |config|
          config.gemini_api_key = "test"
          config.gemini_api_base = "#{base}/v1beta"
        end

        context.upload(DOCUMENT, provider: :gemini, content_type: "application/x-custom")

        requests.first.resource.should contain("/upload/v1beta/files")
        requests.first.headers["X-Goog-Upload-Header-Content-Type"].should eq("application/x-custom")
      end
    end
  end

  describe "internal chat uploads" do
    it "sends OpenRouter no purpose, which its Files API cannot carry" do
      instance = provider(Providers::OpenRouter)
      attachment = CrystalLLM::Attachment.new(Path[DOCUMENT])

      %w[chat_completions responses].each do |name|
        instance.protocols[name].new(instance).spec_provider_file_upload_options(attachment).should be_empty
      end
    end
  end
end
