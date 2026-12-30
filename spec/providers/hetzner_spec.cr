# ported from spec/ruby_llm/providers/hetzner_spec.rb @ ruby_llm 2.3.0
#
# ruby_llm drives these through Chat; here most go through the provider and
# its protocol, against a local server. The live examples run against the
# responses upstream recorded for them (see `RecordedChat`).
require "../spec_helper"
require "../support/compatible_providers"
require "../support/recorded_chat"

private MODEL_ID = "Aleph-Alpha/Kolibri-1"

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

private class HetznerWeather < CrystalLLM::Tool
  description "Weather for a city"
  parameter :city

  def self.tool_name : String
    "weather"
  end

  def execute(city : String)
    "Sunny in #{city}"
  end
end

# Points the global configuration at the server.
private def configure(base : String) : Nil
  CrystalLLM::Provider.register(:hetzner, CrystalLLM::Providers::Hetzner)
  CompatSpec.configure do |config|
    config.hetzner_api_key = "test-key"
    config.hetzner_api_base = "#{base}/v1"
  end
end

private def chat(base : String) : CrystalLLM::Chat
  configure(base)
  CrystalLLM.chat(model: MODEL_ID, provider: :hetzner)
end

private def plain_text(status : Int32, body : String, headers = {} of String => String) : FakeLLM::Reply
  FakeLLM::Reply.new(status: status, body: body, content_type: "text/plain", headers: headers)
end

# Answers with what upstream recorded for one of its live examples.
private def recorded(example : String, & : Array(TransportSpec::Request) ->) : Nil
  RecordedChat.with_provider("hetzner", "providers_hetzner_#{example}") { |requests| yield requests }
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

  it "runs tool calls that arrive with a stop finish reason" do
    call = {id: "chatcmpl-tool-1", type: "function", function: {name: "weather", arguments: %({"city":"Berlin"})}}
    asked = FakeLLM.json({model: MODEL_ID, choices: [{index: 0, finish_reason: "stop",
                                                      message: {role: "assistant", content: "", tool_calls: [call]}}]})
    CompatSpec.with_server(asked, CompatSpec.completion("It is sunny in Berlin.", model: MODEL_ID)) do |base, requests|
      response = chat(base).with_tools(HetznerWeather).ask("Weather in Berlin?")

      response.content.should eq("It is sunny in Berlin.")
      CompatSpec.body(requests.last)["messages"].as_a.count { |message|
        message["role"] == "tool" && message["content"] == "Sunny in Berlin"
      }.should eq(1)
    end
  end

  describe "thinking controls" do
    it "sends the effort as given and leaves the levels to the API" do
      rendered = render([CompatSpec.user("Hello")], thinking: CrystalLLM::Thinking::Config.new(effort: "minimal"))

      rendered["reasoning_effort"].should eq("minimal")
    end

    {"Aleph-Alpha/Kolibri-1" => %w[minimal low medium high xhigh max],
     "zai-org/GLM-5.3"       => %w[low high max],
     "zai-org/GLM-5.3-Flash" => %w[low high max]}.each do |id, efforts|
      it "takes every effort #{id} documents" do
        recorded("thinking_controls_with_the_live_api_takes_every_effort_#{id.downcase.gsub(/[\/.]/, "_")}_documents") do |requests|
          efforts.each do |effort|
            response = CrystalLLM.chat(model: id, provider: :hetzner).with_thinking(effort: effort)
              .with_max_output_tokens(24).ask("Say ok")

            (response.content.presence || response.thinking.try(&.text)).to_s.should_not be_empty
            next if %w[minimal low].includes?(effort)

            response.tokens.thinking.not_nil!.should be > 0
          end
          requests.map { |request| CompatSpec.body(request)["reasoning_effort"].as_s }.should eq(efforts)
        end
      end
    end

    it "answers without thinking when Kolibri 1 takes :none" do
      recorded("thinking_controls_with_the_live_api_answers_without_thinking_when_kolibri_1_takes_none") do |_requests|
        response = CrystalLLM.chat(model: "Aleph-Alpha/Kolibri-1", provider: :hetzner).with_thinking(effort: :none)
          .with_max_output_tokens(8).ask("Say ok")

        response.thinking.should be_nil
        response.tokens.thinking.should eq(0)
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

  describe "cache accounting" do
    it "reports cached prompt tokens as cache reads and created ones as input, as Hetzner bills them" do
      reply = FakeLLM.json({model: MODEL_ID, choices: [{message: {role: "assistant", content: "ok"}, finish_reason: "stop"}],
                            usage: {prompt_tokens: 6969, completion_tokens: 2, total_tokens: 6971,
                                    prompt_tokens_details: {cached_tokens: 1600, created_cache_tokens: 5360}}})
      CompatSpec.with_server(reply) do |base, _requests|
        tokens = complete(base).tokens

        {tokens.input, tokens.cache_read, tokens.cache_write}.should eq({5369, 1600, 0})
      end
    end

    it "reports no cache writes when the response carries no usage" do
      reply = FakeLLM.json({model: MODEL_ID, choices: [{message: {role: "assistant", content: "ok"}, finish_reason: "stop"}]})
      CompatSpec.with_server(reply) { |base, _requests| complete(base).tokens.cache_write.should be_nil }
    end

    it "reads a long prompt from the cache the second time" do
      recorded("prompt_caching_with_the_live_api_reads_a_long_prompt_from_the_cache_the_second_time") do |_requests|
        rules = Array.new(400) { |index| "Rule #{index}: always be kind to the number #{index * 7}." }.join(' ')
        tokens = Array.new(2) do
          CrystalLLM.chat(model: MODEL_ID, provider: :hetzner).with_instructions(rules).with_thinking(effort: :none)
            .with_max_output_tokens(8).ask("Say ok").tokens
        end

        tokens.map(&.cache_write).should eq([0, 0])
        tokens.last.cache_read.not_nil!.should be > 0
        tokens.map { |used| used.input.not_nil! + used.cache_read.not_nil! }.uniq.size.should eq(1)
      end
    end
  end

  describe "errors" do
    it "raises UnauthorizedError for the plain-text 401 a bad token or unknown model gets" do
      CompatSpec.with_server(plain_text(401, "inference error: Unauthorized - unauthorized")) do |base, _requests|
        expect_raises(CrystalLLM::UnauthorizedError, /unauthorized/) { complete(base) }
      end
    end

    it "retries the rate limit, which lifts after Retry-After" do
      reply = plain_text(429, "ResourceExhausted - rate limit exceeded", {"Retry-After" => "0"})
      CompatSpec.with_server(reply) do |base, requests|
        expect_raises(CrystalLLM::RateLimitError, /rate limit exceeded/) { complete(base) }
        requests.size.should eq(2)
      end
    end

    it "raises PaymentRequiredError without retrying when the monthly cap is spent" do
      CompatSpec.with_server(plain_text(429, "ResourceExhausted - token limit exceeded")) do |base, requests|
        expect_raises(CrystalLLM::PaymentRequiredError, /token limit exceeded/) { complete(base) }
        requests.size.should eq(1)
      end
    end
  end

  it "embeds through the OpenAI-compatible endpoint" do
    reply = FakeLLM.json({object: "list", model: "BAAI/bge-m3", usage: {prompt_tokens: 3, total_tokens: 3},
                          data: [{object: "embedding", index: 0, embedding: [0.1, 0.2]}]})
    CompatSpec.with_server(reply) do |base, requests|
      configure(base)
      embedding = CrystalLLM.embed("Hello", model: "BAAI/bge-m3", provider: :hetzner)

      embedding.vectors.should eq([0.1, 0.2])
      embedding.tokens.input.should eq(3)
      requests.first.resource.should eq("/v1/embeddings")
      CompatSpec.body(requests.first).should eq(JSON.parse(%({"model": "BAAI/bge-m3", "input": "Hello"})))
    end
  end

  describe "token counting" do
    it "counts through the Messages route with the bearer token" do
      CompatSpec.with_server(FakeLLM.json({input_tokens: 19})) do |base, requests|
        chat(base).with_instructions("Be terse.").count_tokens("Hello").should eq(19)

        requests.size.should eq(1)
        requests.first.resource.should eq("/v1/messages/count_tokens")
        requests.first.headers["Authorization"].should eq("Bearer test-key")
        requests.first.headers.has_key?("X-Api-Key").should be_false
        body = CompatSpec.body(requests.first)
        body["model"].should eq(MODEL_ID)
        body["system"].should eq(JSON.parse(%([{"type": "text", "text": "Be terse."}])))
        body["messages"].should eq(JSON.parse(%([{"role": "user", "content": [{"type": "text", "text": "Hello"}]}])))
      end
    end

    it "counts a chat with cache settings, which Hetzner takes no option for" do
      CompatSpec.with_server(FakeLLM.json({input_tokens: 19})) do |base, requests|
        count = chat(base).with_instructions("Policy", cache_until_here: true).with_caching(key: "tenant-1")
          .count_tokens("Hello")

        count.should eq(19)
        requests.size.should eq(1)
        requests.first.body.should_not contain("cache_control")
      end
    end

    it "sends remote images inline, because Hetzner cannot fetch URLs" do
      png = File.read(Path[CompatSpec::FIXTURES, "ruby.png"])
      CompatSpec.with_server(FakeLLM::Reply.new(body: png, content_type: "image/png"),
        FakeLLM.json({input_tokens: 19})) do |base, requests|
        chat(base).ask_later("What is this?", with: "#{base}/ruby.png").count_tokens

        image = CompatSpec.body(requests.last)["messages"][0]["content"].as_a.find! { |block| block["type"] == "image" }
        image["source"].should eq(JSON.parse(
          {type: "base64", media_type: "image/png", data: Base64.strict_encode(png)}.to_json))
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
        {id: "Aleph-Alpha/Kolibri-1", object: "model", created: 1_793_376_154, owned_by: "hetzner", max_model_len: 262_144},
        {id: "BAAI/bge-m3", object: "model", created: 1_793_626_955, owned_by: "hetzner", max_model_len: 8192},
      ]})
      CompatSpec.with_server(listing) do |base, requests|
        CrystalLLM::Provider.register(:hetzner, CrystalLLM::Providers::Hetzner)
        models = provider("#{base}/v1").list_models

        requests.first.resource.should eq("/v1/models")
        models.map(&.id).should eq(%w[Aleph-Alpha/Kolibri-1 BAAI/bge-m3])
        models.map(&.provider).uniq.should eq(["hetzner"])
      end
    end
  end
end
