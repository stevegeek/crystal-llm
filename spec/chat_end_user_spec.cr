require "./spec_helper"
require "./support/chat_helpers"
require "./support/openai_provider"

# ported from spec/ruby_llm/chat_end_user_spec.rb @ ruby_llm 2.2.3. The
# OpenAI examples render through the OpenAI provider; the fake provider maps
# the identifier to `user`, and an OpenAI-compatible service that is not
# OpenAI stands for a provider without an equivalent field.
# Not ported: "maps to metadata.user_id on Anthropic", "maps to user_id on
# DeepSeek", and "maps to user on OpenRouter" (those providers are not used
# by these specs); "drops the identifier for providers without an equivalent
# field" runs on the OpenAI-compatible service instead of Gemini.
module ChatEndUserSpec
  MODEL = "gpt-5.4-nano"

  def self.openai_chat(protocol : String? = nil) : CrystalLLM::Chat
    CrystalLLM.config.openai_api_key = "test-key"
    CrystalLLM::Provider.register(:openai, CrystalLLM::Providers::OpenAI)
    CrystalLLM.chat(model: MODEL, provider: :openai, protocol: protocol)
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

    it "maps to user on the fake provider" do
      payload = ChatEndUserSpec.render_with_identifier(ChatSpec.chat)

      payload["user"].should eq("user-123")
    end

    it "drops the identifier for providers without an equivalent field" do
      CrystalLLM.config.compatible_api_key = "test-key"
      CrystalLLM::Provider.register(:compatible, OpenAISpec::Compatible)
      chat = CrystalLLM.chat(model: "compatible-1", provider: :compatible, assume_model_exists: true)

      payload = ChatEndUserSpec.render_with_identifier(chat)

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
