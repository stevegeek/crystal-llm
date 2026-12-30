# ported from spec/ruby_llm/chat_error_spec.rb @ ruby_llm 2.3.0
# The live examples that loop over CHAT_MODELS run once against the fake
# provider, whose server answers as a provider does when the key is wrong
# or the conversation overflows the window. The DeepSeek examples run on
# OpenAI's Chat Completions, the protocol DeepSeek speaks. Every upstream
# example is ported.

require "./spec_helper"
require "./support/chat_helpers"
require "./support/openai_provider"

module ChatErrorSpec
  def self.look_like_json?(text : String) : Bool
    text.strip.starts_with?('{') || text.strip.starts_with?('[')
  end

  def self.deepseek_like_chat(base : String) : CrystalLLM::Chat
    ChatSpec.configure
    CrystalLLM::Provider.register(:openai, CrystalLLM::Providers::OpenAI)
    CrystalLLM.config.openai_api_key = "test-key"
    CrystalLLM.config.openai_api_base = "#{base}/v1"
    CrystalLLM.chat(model: "deepseek-chat-stand-in", provider: :openai, protocol: :chat_completions,
      assume_model_exists: true)
  end
end

describe CrystalLLM::Chat do
  describe "error handling" do
    it "raises appropriate auth error" do
      ChatSpec.with_server(FakeLLM.error(401, "Invalid API key provided")) do
        CrystalLLM.config.fake_api_key = "invalid-key"
        chat = CrystalLLM.chat(model: "fake-1")

        error = expect_raises(CrystalLLM::UnauthorizedError) { chat.ask("Hello") }
        error.should be_a(CrystalLLM::Error)
        error.response.should_not be_nil
        message = error.message.not_nil!
        message.should_not be_empty
        # Error should be human readable
        ChatErrorSpec.look_like_json?(message).should be_false
        # Should be properly capitalized readable text
        message.should match(/^[A-Za-z]/)
      end
    end
  end

  describe "real error scenarios" do
    it "handles context length exceeded errors" do
      ChatSpec.with_server(FakeLLM.error(400, "This model's maximum context length is 128000 tokens.")) do |requests|
        chat = CrystalLLM.chat(model: "fake-1")
        massive_text = "a" * 1_000_000
        5.times do
          chat.add_message(role: :user, content: massive_text)
          chat.add_message(role: :assistant, content: massive_text)
        end

        error = expect_raises(CrystalLLM::ContextLengthExceededError) { chat.ask("Hi") }
        message = error.message.not_nil!
        ChatErrorSpec.look_like_json?(message).should be_false
        message.should match(/^[A-Za-z]/)
        ChatSpec.payload(requests.first)["messages"].as_a.size.should eq(11)
      end
    end
  end

  describe "responses without a completion message" do
    it "raises a CrystalLLM::Error instead of an obscure NoMethodError" do
      OpenAISpec.with_base([FakeLLM.json({choices: [] of String})]) do |base|
        chat = ChatErrorSpec.deepseek_like_chat(base)

        error = expect_raises(CrystalLLM::Error, "Provider returned no completion message") { chat.ask("Hello") }
        error.message.should eq("Provider returned no completion message")
        error.response.should_not be_nil
      end
    end

    it "surfaces the finish_reason when the provider gives one" do
      OpenAISpec.with_base([FakeLLM.json({choices: [{finish_reason: "content_filter"}]})]) do |base|
        chat = ChatErrorSpec.deepseek_like_chat(base)

        error = expect_raises(CrystalLLM::Error) { chat.ask("Hello") }
        error.message.should eq("Provider returned no completion message (finish_reason: content_filter)")
      end
    end
  end

  describe "#add_message with nil" do
    it "raises ArgumentError instead of an obscure NoMethodError" do
      chat = ChatSpec.chat

      expect_raises(ArgumentError, "Message cannot be nil") { chat.add_message(nil) }
    end
  end
end
