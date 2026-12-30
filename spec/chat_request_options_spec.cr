# ported from spec/ruby_llm/chat_request_options_spec.rb @ ruby_llm 2.3.0.
# The live examples that loop over the chat models run once each: the
# OpenAI ones against a local server speaking the Responses API and Chat
# Completions, the others against the fake provider, checking that the
# provider options reach the request and the scripted JSON answer parses.
# Not ported: "requires provider options" (`with_provider_options` without
# an argument does not compile in Crystal).

require "./spec_helper"
require "./support/chat_helpers"
require "./support/openai_provider"

module ChatRequestOptionsSpec
  MODEL  = "gpt-5.4-nano"
  PROMPT = "What is the square root of 64? Answer with a JSON object with the key `result`."

  def self.openai_chat(protocol : String? = nil, api_base : String? = nil) : CrystalLLM::Chat
    ChatSpec.configure
    CrystalLLM.config.openai_api_key = "test-key"
    CrystalLLM.config.openai_api_base = api_base
    CrystalLLM::Provider.register(:openai, CrystalLLM::Providers::OpenAI)
    CrystalLLM.chat(model: MODEL, provider: :openai, protocol: protocol, assume_model_exists: true)
  end

  # A chat on *provider* with a placeholder key, for examples that only
  # render.
  def self.chat_on(provider : Symbol, model : String) : CrystalLLM::Chat
    config = CrystalLLM.config
    case provider
    when :anthropic
      CrystalLLM::Provider.register(:anthropic, CrystalLLM::Providers::Anthropic)
      config.anthropic_api_key = "test-key"
    when :deepseek
      CrystalLLM::Provider.register(:deepseek, CrystalLLM::Providers::DeepSeek)
      config.deepseek_api_key = "test-key"
    when :gemini
      CrystalLLM::Provider.register(:gemini, CrystalLLM::Providers::Gemini)
      config.gemini_api_key = "test-key"
    end
    CrystalLLM.chat(model: model, provider: provider)
  end

  def self.responses_reply(text : String) : FakeLLM::Reply
    FakeLLM.json({
      id: "resp_1", object: "response", status: "completed", model: MODEL,
      output: [{type: "message", id: "msg_1", role: "assistant", status: "completed",
                content: [{type: "output_text", text: text, annotations: [] of String}]}],
      usage: {input_tokens: 9, output_tokens: 3, total_tokens: 12},
    })
  end

  def self.chat_completions_reply(text : String) : FakeLLM::Reply
    FakeLLM.json({
      id: "chatcmpl-1", object: "chat.completion", model: MODEL,
      choices: [{index: 0, message: {role: "assistant", content: text}, finish_reason: "stop"}],
      usage: {prompt_tokens: 9, completion_tokens: 3, total_tokens: 12},
    })
  end
end

describe CrystalLLM::Chat do
  describe "#with_max_output_tokens" do
    it "maps to max_output_tokens for openai" do
      payload = ChatRequestOptionsSpec.openai_chat.with_max_output_tokens(1234).render

      payload["max_output_tokens"].should eq(1234)
    end

    {
      anthropic: {model: "claude-haiku-4-5", key: "max_tokens"},
      deepseek:  {model: "deepseek-v4-flash", key: "max_tokens"},
    }.each do |provider, config|
      it "maps to #{config[:key]} for #{provider}" do
        payload = ChatRequestOptionsSpec.chat_on(provider, config[:model]).with_max_output_tokens(1234).render

        payload[config[:key]].should eq(1234)
      end
    end

    it "maps to generationConfig.maxOutputTokens for gemini" do
      payload = ChatRequestOptionsSpec.chat_on(:gemini, "gemini-2.5-flash").with_max_output_tokens(1234).render

      payload["generationConfig"]["maxOutputTokens"].should eq(1234)
    end

    it "clears the limit with with_max_output_tokens(nil)" do
      payload = ChatRequestOptionsSpec.openai_chat.with_max_output_tokens(1234).with_max_output_tokens(nil).render

      payload.has_key?("max_output_tokens").should be_false
    end
  end

  describe "with params" do
    it "clears provider options with with_provider_options(nil)" do
      chat = ChatSpec.chat.with_provider_options(max_tokens: 100)

      chat.with_provider_options(nil)

      chat.provider_options.should be_empty
    end

    # Providers on the Responses API take a JSON object mode as
    # {text: {format: {type: 'json_object'}}}; on Chat Completions it's
    # {response_format: {type: 'json_object'}}.
    it "requires provider options" do
      chat = ChatSpec.chat

      expect_raises(ArgumentError, "needs options") { chat.with_provider_options }
    end

    it "openai supports response_format param" do
      OpenAISpec.with_base([ChatRequestOptionsSpec.responses_reply(%({"result": 8}))]) do |base, requests|
        chat = ChatRequestOptionsSpec.openai_chat(api_base: "#{base}/v1")
          .with_provider_options(text: {format: {type: "json_object"}})

        response = chat.ask(ChatRequestOptionsSpec::PROMPT)

        JSON.parse(response.content.not_nil!).should eq(JSON.parse(%({"result": 8})))
        ChatSpec.payload(requests.first)["text"]["format"].should eq(JSON.parse(%({"type": "json_object"})))
      end
    end

    it "openai on Chat Completions supports response_format param" do
      OpenAISpec.with_base([ChatRequestOptionsSpec.chat_completions_reply(%({"result": 8}))]) do |base, requests|
        chat = ChatRequestOptionsSpec.openai_chat("chat_completions", "#{base}/v1")
          .with_provider_options(response_format: {type: "json_object"})

        response = chat.ask(ChatRequestOptionsSpec::PROMPT)

        JSON.parse(response.content.not_nil!).should eq(JSON.parse(%({"result": 8})))
        ChatSpec.payload(requests.first)["response_format"].should eq(JSON.parse(%({"type": "json_object"})))
      end
    end

    # Some providers take a nested param, such as
    # {generationConfig: {responseMimeType: ..., responseSchema: ...}}.
    it "fake supports a nested responseSchema param" do
      ChatSpec.with_server(FakeLLM.message(%({"result": 8}))) do |requests|
        chat = CrystalLLM.chat(model: "fake-1")
          .with_provider_options(
            generationConfig: {
              responseMimeType: "application/json",
              responseSchema:   {
                type:       "OBJECT",
                properties: {result: {type: "NUMBER"}},
              },
            }
          )

        response = chat.ask(ChatRequestOptionsSpec::PROMPT)

        JSON.parse(response.content.not_nil!).should eq(JSON.parse(%({"result": 8})))
        ChatSpec.payload(requests.first)["generationConfig"]["responseSchema"]["properties"]["result"]["type"]
          .should eq("NUMBER")
      end
    end

    it "fake supports json_schema response_format param" do
      ChatSpec.with_server(FakeLLM.message(%({"result": 8}))) do |requests|
        chat = CrystalLLM.chat(model: "fake-1")
          .with_provider_options(
            response_format: {
              type:        "json_schema",
              json_schema: {
                schema: {
                  type:       "object",
                  properties: {result: {type: "number"}},
                  required:   ["result"],
                },
              },
            }
          )

        response = chat.ask(ChatRequestOptionsSpec::PROMPT)

        JSON.parse(response.content.not_nil!).should eq(JSON.parse(%({"result": 8})))
        ChatSpec.payload(requests.first)["response_format"]["type"].should eq("json_schema")
      end
    end

    it "fake supports service_tier param" do
      ChatSpec.with_server(FakeLLM.message(%("result": 8}))) do |requests|
        chat = CrystalLLM.chat(model: "fake-1").with_provider_options(service_tier: "standard_only")

        chat.add_message(role: :user, content: ChatRequestOptionsSpec::PROMPT)

        # A provider without a JSON object mode can be steered by adding a
        # leading '{' as assistant, which is then prepended to the content.
        chat.add_message(role: :assistant, content: "{")

        response = chat.generate

        JSON.parse("{" + response.content.not_nil!).should eq(JSON.parse(%({"result": 8})))
        payload = ChatSpec.payload(requests.first)
        payload["service_tier"].should eq("standard_only")
        payload["messages"].as_a.last.should eq(JSON.parse(%({"role": "assistant", "content": "{"})))
      end
    end

    it "fake supports top_k param" do
      ChatSpec.with_server(FakeLLM.message(%("result": 8}))) do |requests|
        chat = CrystalLLM.chat(model: "fake-1").with_provider_options(top_k: 5)

        chat.add_message(role: :user, content: ChatRequestOptionsSpec::PROMPT)

        # See the service_tier example for steering the model toward a JSON
        # object response.
        chat.add_message(role: :assistant, content: "{")

        response = chat.generate

        JSON.parse("{" + response.content.not_nil!).should eq(JSON.parse(%({"result": 8})))
        ChatSpec.payload(requests.first)["top_k"].should eq(5)
      end
    end
  end
end
