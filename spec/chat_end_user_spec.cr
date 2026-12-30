# ported from spec/ruby_llm/chat_end_user_spec.rb @ ruby_llm 2.3.0. Each
# example renders on the provider upstream names, with a placeholder key.

require "./spec_helper"

module ChatEndUserSpec
  MODEL = "gpt-5.4-nano"

  def self.openai_chat(protocol : String? = nil) : CrystalLLM::Chat
    CrystalLLM.config.openai_api_key = "test-key"
    CrystalLLM::Provider.register(:openai, CrystalLLM::Providers::OpenAI)
    CrystalLLM.chat(model: MODEL, provider: :openai, protocol: protocol)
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
    when :openrouter
      CrystalLLM::Provider.register(:openrouter, CrystalLLM::Providers::OpenRouter)
      config.openrouter_api_key = "test-key"
    when :gemini
      CrystalLLM::Provider.register(:gemini, CrystalLLM::Providers::Gemini)
      config.gemini_api_key = "test-key"
    end
    CrystalLLM.chat(model: model, provider: provider)
  end

  def self.render_with_identifier(chat : CrystalLLM::Chat, identifier : String = "user-123") : Hash(String, JSON::Any)
    chat.with_end_user(identifier).ask_later("Hello").render
  end
end

describe CrystalLLM::Chat do
  describe "#with_end_user" do
    it "returns self and remembers the identifier" do
      chat = ChatEndUserSpec.openai_chat

      chat.with_end_user("user-123").should be(chat)
      chat.end_user.should eq("user-123")
    end

    it "aliases with_end_user" do
      chat = ChatEndUserSpec.openai_chat.with_end_user("user-123")

      chat.end_user.should eq("user-123")
    end

    it "clears the identifier when given nil" do
      chat = ChatEndUserSpec.openai_chat.with_end_user("user-123")

      chat.with_end_user(nil).end_user.should be_nil
    end

    it "sends nothing when no identifier is set" do
      payload = ChatEndUserSpec.openai_chat.ask_later("Hello").render

      payload.has_key?("safety_identifier").should be_false
    end
  end

  describe "provider mapping" do
    it "maps to safety_identifier on the OpenAI Responses API" do
      payload = ChatEndUserSpec.render_with_identifier(ChatEndUserSpec.openai_chat("responses"))

      payload["safety_identifier"].should eq("user-123")
    end

    it "maps to safety_identifier on OpenAI Chat Completions" do
      payload = ChatEndUserSpec.render_with_identifier(ChatEndUserSpec.openai_chat("chat_completions"))

      payload["safety_identifier"].should eq("user-123")
    end

    it "maps to metadata.user_id on Anthropic" do
      payload = ChatEndUserSpec.render_with_identifier(ChatEndUserSpec.chat_on(:anthropic, "claude-haiku-4-5"))

      payload["metadata"]["user_id"].should eq("user-123")
    end

    it "maps to user_id on DeepSeek" do
      payload = ChatEndUserSpec.render_with_identifier(ChatEndUserSpec.chat_on(:deepseek, "deepseek-v4-flash"))

      payload["user_id"].should eq("user-123")
    end

    it "maps to user on OpenRouter" do
      payload = ChatEndUserSpec.render_with_identifier(ChatEndUserSpec.chat_on(:openrouter, "claude-haiku-4-5"))

      payload["user"].should eq("user-123")
    end

    it "drops the identifier for providers without an equivalent field" do
      payload = ChatEndUserSpec.render_with_identifier(ChatEndUserSpec.chat_on(:gemini, "gemini-2.5-flash"))

      payload.to_json.should_not contain("user-123")
    end

    it "lets provider options override the mapped value" do
      payload = ChatEndUserSpec.openai_chat
        .with_end_user("user-123")
        .with_provider_options(safety_identifier: "override")
        .ask_later("Hello")
        .render

      payload["safety_identifier"].should eq("override")
    end
  end
end
