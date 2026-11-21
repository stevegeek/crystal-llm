# ported from spec/ruby_llm/providers/hetzner_spec.rb @ ruby_llm 2.2.3
#
# ruby_llm drives these through Chat; here they go through the provider and
# its protocol, against a local server.
require "../spec_helper"
require "../support/compatible_providers"

private MODEL_ID = "Qwen3.8-27B"

private def config(base : String? = nil) : CrystalLLM::Configuration
  CompatSpec.config do |config|
    config.hetzner_api_key = "test-key"
    config.hetzner_api_base = base
  end
end

private def provider(base : String? = nil) : CrystalLLM::Providers::Hetzner
  CrystalLLM::Providers::Hetzner.new(config(base))
end

private def model : CrystalLLM::Model
  CompatSpec.model(MODEL_ID, "hetzner")
end

private def protocol : CrystalLLM::Providers::Hetzner::ChatCompletions
  CrystalLLM::Providers::Hetzner::ChatCompletions.new(provider, model)
end

private def render(messages : Array(CrystalLLM::Message), **options) : JSON::Any
  JSON::Any.new(provider.render(messages, **options, tools: CompatSpec.tools, temperature: nil, model: model))
end

private def complete(base : String, **options) : CrystalLLM::Message
  provider("#{base}/v1").complete([CompatSpec.user("Hello")], **options, tools: CompatSpec.tools,
    temperature: nil, model: model)
end

private def caching(text : String) : CrystalLLM::Protocol::Payload
  JSON.parse(text).as_h
end

describe CrystalLLM::Providers::Hetzner do
  it "speaks the Hetzner dialect of Chat Completions" do
    CrystalLLM::Providers::Hetzner.protocols
      .should eq({"chat_completions" => CrystalLLM::Providers::Hetzner::ChatCompletions})
    (CrystalLLM::Providers::Hetzner::ChatCompletions < CrystalLLM::Protocols::ChatCompletions).should be_true
  end

  it "declares provider configuration" do
    CrystalLLM::Providers::Hetzner.configuration_options.should eq(%w[hetzner_api_key hetzner_api_base])
    CrystalLLM::Providers::Hetzner.configuration_requirements.should eq(%w[hetzner_api_key])
  end

  it "defaults to the Hetzner Inference endpoint and sends a bearer token" do
    provider.api_base.should eq("https://inference.hetzner.com/v1")
    provider.headers.should eq({"Authorization" => "Bearer test-key"})
  end

  it "talks to a configured endpoint instead of the default" do
    provider("https://hetzner-proxy.example.com/api/v1").api_base.should eq("https://hetzner-proxy.example.com/api/v1")
  end

  it "rejects a base that ends in an endpoint path" do
    expect_raises(CrystalLLM::ConfigurationError, /hetzner_api_base should look like/) do
      provider("https://inference.hetzner.com/v1/chat/completions")
    end
  end

  it "is a remote provider that requires an API key" do
    CrystalLLM::Provider.register(:hetzner, CrystalLLM::Providers::Hetzner)

    CrystalLLM::Providers::Hetzner.local?.should be_false
    CrystalLLM::Provider.providers["hetzner"].should eq(CrystalLLM::Providers::Hetzner)
    CrystalLLM::Providers::Hetzner.slug.should eq("hetzner")
    CrystalLLM::Providers::Hetzner.remote?.should be_true
    CrystalLLM::Providers::Hetzner.configured?(CrystalLLM::Configuration.new).should be_false
    CrystalLLM::Providers::Hetzner.configured?(config).should be_true
  end

  it "allows model ids missing from the registry" do
    CrystalLLM::Providers::Hetzner.assume_models_exist?.should be_true
  end

  it "reads the models.dev hetzner catalog" do
    CrystalLLM::Providers::Hetzner.models_dev_provider_ids.should eq(%w[hetzner])
  end

  it "reads string error bodies" do
    provider.parse_error(CompatSpec.response(%({"error":"unauthorized"}), status: 401)).should eq("unauthorized")
  end

  describe "chat" do
    it "sends instructions with the system role and parses the reply" do
      reply = FakeLLM.json({id: "chatcmpl-1", object: "chat.completion", model: MODEL_ID,
                            choices: [{index: 0, message: {role: "assistant", content: "Hallo!"},
                                       finish_reason: "stop"}],
                            usage: {prompt_tokens: 12, completion_tokens: 3, total_tokens: 15}})
      CompatSpec.with_server(reply) do |base, requests|
        messages = [CrystalLLM::Message.new(role: "system", content: "Answer in German."), CompatSpec.user("Hello")]
        response = provider("#{base}/v1").complete(messages, tools: CompatSpec.tools, temperature: nil, model: model)

        response.content.should eq("Hallo!")
        response.tokens.input.should eq(12)
        response.tokens.output.should eq(3)
        requests.size.should eq(1)
        requests.first.resource.should eq("/v1/chat/completions")
        requests.first.headers["Authorization"].should eq("Bearer test-key")
        body = CompatSpec.body(requests.first)
        body["model"].should eq(MODEL_ID)
        body["messages"][0].should eq(JSON.parse(%({"role": "system", "content": "Answer in German."})))
        body.as_h.has_key?("max_completion_tokens").should be_false
      end
    end
  end

  describe "thinking controls" do
    it "reports a reasoning effort the model rejects as an unsupported thinking parameter" do
      rejected = FakeLLM.json({error: {
        message: "Unexpected reasoning effort high. Supported types are xhigh (default), medium, and low.",
        type: "BadRequestError", param: nil, code: 400,
      }}, status: 400)
      CompatSpec.with_server(rejected) do |base, requests|
        error = expect_raises(CrystalLLM::UnsupportedParameterError, /Supported types are xhigh/) do
          complete(base, thinking: CrystalLLM::Thinking::Config.new(effort: "high"))
        end

        error.parameter.should eq("thinking")
        CompatSpec.body(requests.first)["reasoning_effort"].should eq("high")
      end
    end

    it "names the parameter the API points at, as Chat Completions does" do
      rejected = FakeLLM.json({error: {message: "Unsupported parameter", param: "temperature",
                                       code: "unsupported_parameter"}}, status: 400)
      CompatSpec.with_server(rejected) do |base, _|
        error = expect_raises(CrystalLLM::UnsupportedParameterError) { complete(base) }

        error.parameter.should eq("temperature")
      end
    end

    it "leaves other bad requests as they are" do
      rejected = FakeLLM.json({error: {message: "Invalid response_format", type: "BadRequestError", param: nil,
                                       code: 400}}, status: 400)
      CompatSpec.with_server(rejected) do |base, _|
        error = expect_raises(CrystalLLM::BadRequestError, /Invalid response_format/) { complete(base) }

        error.should_not be_a(CrystalLLM::UnsupportedParameterError)
      end
    end
  end

  describe "prompt caching" do
    it "marks no cache boundary, because the API ignores one" do
      rendered = render([CompatSpec.user("A long handbook").cache_until_here])

      rendered.to_json.should_not contain("prompt_cache_breakpoint")
      rendered["messages"][0]["content"].should eq("A long handbook")
    end

    it "sends no cache key, because caching takes no request option" do
      rendered = render([CompatSpec.user("Hello")], caching: caching(%({"key": "tenant-1"})))

      rendered.as_h.has_key?("prompt_cache_key").should be_false
      rendered.as_h.has_key?("prompt_cache_options").should be_false
    end

    it "refuses an explicit cache id, which names content the prompt relies on" do
      expect_raises(ArgumentError, /:id/) do
        render([CompatSpec.user("Hello")], caching: caching(%({"id": "cached-content-1"})))
      end
    end
  end

  describe "attachments" do
    it "sends remote images inline, because Hetzner cannot fetch URLs" do
      png = File.read(Path[CompatSpec::FIXTURES, "ruby.png"])
      CompatSpec.with_server(FakeLLM::Reply.new(body: png, content_type: "image/png")) do |base, requests|
        image = CrystalLLM::Attachment.new("#{base}/ruby.png")

        content = render([CompatSpec.user("What is this?", attachments: [image])])["messages"][0]["content"]

        requests.first.resource.should eq("/ruby.png")
        content[0].should eq(JSON.parse(%({"type": "text", "text": "What is this?"})))
        content[1].should eq(JSON.parse(
          {type: "image_url", image_url: {url: "data:image/png;base64,#{Base64.strict_encode(png)}"}}.to_json))
      end
    end

    it "sends a local image inline without a detail" do
      content = render([CompatSpec.user("What is this?", attachments: [CompatSpec.image(resolution: "low")])])
      part = content["messages"][0]["content"][1]

      part["image_url"]["url"].as_s.should start_with("data:image/png;base64,")
      part["image_url"].as_h.has_key?("detail").should be_false
    end

    it "sends text files as text" do
      text = CrystalLLM::Attachment.new(Path[CompatSpec::FIXTURES, "ruby.txt"])

      part = render([CompatSpec.user("Read this", attachments: [text])])["messages"][0]["content"][1]

      part["type"].should eq("text")
      protocol.supported_attachment?(text).should be_true
    end

    it "rejects documents and audio, which the models do not accept" do
      pdf = CrystalLLM::Attachment.new(IO::Memory.new("%PDF-1.4"), filename: "sample.pdf")
      audio = CrystalLLM::Attachment.new(IO::Memory.new("RIFF"), filename: "ruby.wav")

      expect_raises(CrystalLLM::UnsupportedAttachmentError) do
        render([CompatSpec.user("Read this", attachments: [pdf])])
      end
      expect_raises(CrystalLLM::UnsupportedAttachmentError) do
        render([CompatSpec.user("Hear this", attachments: [audio])])
      end
      protocol.supported_attachment?(pdf).should be_false
      protocol.supported_attachment?(audio).should be_false
      protocol.supported_attachment?(CompatSpec.image).should be_true
    end
  end

  describe "model listing" do
    it "reads the OpenAI-compatible model list" do
      listing = FakeLLM.json({object: "list", data: [
        {id: "Qwen/Qwen3.6-35B-A3B-FP8", object: "model", created: 1_776_384_000, owned_by: "hetzner"},
        {id: "Qwen3.8-27B", object: "model", created: 1_786_665_600, owned_by: "hetzner"},
      ]})
      CompatSpec.with_server(listing) do |base, requests|
        CrystalLLM::Provider.register(:hetzner, CrystalLLM::Providers::Hetzner)
        models = provider("#{base}/v1").list_models

        requests.first.resource.should eq("/v1/models")
        models.map(&.id).should eq(%w[Qwen/Qwen3.6-35B-A3B-FP8 Qwen3.8-27B])
        models.map(&.provider).uniq.should eq(["hetzner"])
      end
    end
  end
end
