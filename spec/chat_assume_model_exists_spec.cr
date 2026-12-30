# ported from spec/ruby_llm/chat_assume_model_exists_spec.rb @ ruby_llm 2.3.0
# Every upstream example is ported. The registry holds the fake models
# only, so the OpenAI model is missing from it, and the VCR answer comes
# from a local server speaking the Responses API.

require "./spec_helper"
require "./support/chat_helpers"
require "./support/openai_provider"

module ChatAssumeModelExistsSpec
  REAL_MODEL   = "gpt-5.4-nano"
  CUSTOM_MODEL = "my-custom-model"
  PROVIDER     = "openai"

  def self.configure(api_base : String? = nil) : Nil
    ChatSpec.configure
    CrystalLLM::Provider.register(:openai, CrystalLLM::Providers::OpenAI)
    CrystalLLM.config.openai_api_key = "test-key"
    CrystalLLM.config.openai_api_base = api_base
  end

  def self.response(text : String) : FakeLLM::Reply
    FakeLLM.json({
      id: "resp_1", object: "response", status: "completed", model: REAL_MODEL,
      output: [{type: "message", id: "msg_1", role: "assistant", status: "completed",
                content: [{type: "output_text", text: text, annotations: [] of String}]}],
      usage: {input_tokens: 9, output_tokens: 3, total_tokens: 12},
    })
  end
end

describe CrystalLLM::Chat do
  describe "#assume_model_exists" do
    before_each { ChatAssumeModelExistsSpec.configure }

    it "requires provider when assuming model exists" do
      expect_raises(ArgumentError, /Provider must be specified/) do
        CrystalLLM::Chat.new(model: ChatAssumeModelExistsSpec::CUSTOM_MODEL, assume_model_exists: true)
      end
    end

    it "falls back when the model is missing from the registry" do
      chat = CrystalLLM::Chat.new(model: ChatAssumeModelExistsSpec::CUSTOM_MODEL,
        provider: ChatAssumeModelExistsSpec::PROVIDER, assume_model_exists: true)

      chat.model.id.should eq(ChatAssumeModelExistsSpec::CUSTOM_MODEL)
      chat.model.provider.should eq(ChatAssumeModelExistsSpec::PROVIDER)
    end

    it "works with CrystalLLM.chat convenience method" do
      chat = CrystalLLM.chat(model: ChatAssumeModelExistsSpec::CUSTOM_MODEL,
        provider: ChatAssumeModelExistsSpec::PROVIDER, assume_model_exists: true)

      chat.model.id.should eq(ChatAssumeModelExistsSpec::CUSTOM_MODEL)
    end

    it "works with models not in registry but available in API" do
      OpenAISpec.with_base([ChatAssumeModelExistsSpec.response("2 + 2 = 4")]) do |base, requests|
        ChatAssumeModelExistsSpec.configure("#{base}/v1")

        expect_raises(CrystalLLM::ModelNotFoundError) do
          CrystalLLM.chat(model: ChatAssumeModelExistsSpec::REAL_MODEL)
        end

        chat = CrystalLLM.chat(model: ChatAssumeModelExistsSpec::REAL_MODEL,
          provider: ChatAssumeModelExistsSpec::PROVIDER, assume_model_exists: true)

        response = chat.ask("What is 2 + 2?")
        response.content.to_s.should contain("4")
        JSON.parse(requests.first.body)["model"].should eq(ChatAssumeModelExistsSpec::REAL_MODEL)
      end
    end

    it "works with with_model method" do
      chat = CrystalLLM.chat

      chat.with_model(ChatAssumeModelExistsSpec::CUSTOM_MODEL, provider: ChatAssumeModelExistsSpec::PROVIDER,
        assume_model_exists: true)

      chat.model.id.should eq(ChatAssumeModelExistsSpec::CUSTOM_MODEL)
      chat.model.provider.should eq(ChatAssumeModelExistsSpec::PROVIDER)
    end
  end
end
