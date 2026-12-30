# ported from spec/ruby_llm/chat_model_switch_replay_spec.rb @ ruby_llm 2.3.0
# Every example is ported.

require "./spec_helper"
require "./support/chat_helpers"

module ChatModelSwitchReplaySpec
  NOVA   = "amazon.nova-2-lite-v1:0"
  CLAUDE = "claude-haiku-4-5"
  XAI    = "grok-4-1-fast-non-reasoning"

  REASONING = JSON.parse(%([{"reasoningContent": {"reasoningText": {"text": "Checking."}}}]))

  def self.produced_by(model : String) : CrystalLLM::Message
    entry = CrystalLLM::Accounting::Usage::Entry.new(operation: :chat, provider: "bedrock", model: model,
      status: :succeeded)
    CrystalLLM::Message.new(role: :assistant, content: "Done.", thinking: CrystalLLM::Thinking.build(text: "Checking."),
      raw_reasoning: JSON::Any.new({"converse" => REASONING}), usage_entries: [entry])
  end

  def self.render(model : String, message : CrystalLLM::Message) : Hash(String, JSON::Any)
    CrystalLLM::Provider.register(:bedrock, CrystalLLM::Providers::Bedrock)
    CrystalLLM.config.bedrock_region = "us-east-1"
    CrystalLLM.config.bedrock_api_key = "test-key"
    CrystalLLM.config.bedrock_secret_key = "test-secret"
    chat = CrystalLLM.chat(model: model, provider: :bedrock, protocol: :converse)
    chat.add_message(role: :user, content: "Hi")
    chat.add_message(message)
    chat.add_message(role: :user, content: "And now?")
    chat.render
  end

  def self.answered_by(provider : String) : CrystalLLM::Message
    entry = CrystalLLM::Accounting::Usage::Entry.new(operation: :chat, provider: provider, model: "gpt-5.4",
      status: :succeeded)
    CrystalLLM::Message.new(role: :assistant, content: "Done.", phase: "final_answer", usage_entries: [entry])
  end

  def self.answer_item(provider : String, model : String, message : CrystalLLM::Message) : JSON::Any
    CrystalLLM::Provider.register(:openai, CrystalLLM::Providers::OpenAI)
    CrystalLLM::Provider.register(:xai, CrystalLLM::Providers::XAI)
    CrystalLLM.config.openai_api_key = "test-key"
    CrystalLLM.config.xai_api_key = "test-key"
    chat = CrystalLLM.chat(model: model, provider: provider)
    chat.add_message(role: :user, content: "Hi")
    chat.add_message(message)
    chat.add_message(role: :user, content: "And now?")
    chat.render["input"][1]
  end
end

describe CrystalLLM::Chat do
  it "replays the reasoning of another model on the same provider without it" do
    payload = ChatModelSwitchReplaySpec.render(ChatModelSwitchReplaySpec::CLAUDE,
      ChatModelSwitchReplaySpec.produced_by(ChatModelSwitchReplaySpec::NOVA))

    payload["messages"][1]["content"].should eq(JSON.parse(%([{"text": "Done."}])))
  end

  it "replays reasoning to the model that produced it" do
    payload = ChatModelSwitchReplaySpec.render(ChatModelSwitchReplaySpec::NOVA,
      ChatModelSwitchReplaySpec.produced_by(ChatModelSwitchReplaySpec::NOVA))

    JSON.parse(payload["messages"][1]["content"].to_json)
      .should eq(JSON::Any.new(ChatModelSwitchReplaySpec::REASONING.as_a + [JSON.parse(%({"text": "Done."}))]))
  end

  context "with an OpenAI Responses answer" do
    it "sends the phase back to the model that produced it" do
      ChatModelSwitchReplaySpec.answer_item("openai", "gpt-5.4", ChatModelSwitchReplaySpec.answered_by("openai"))["phase"]?
        .should eq("final_answer")
    end

    it "drops the phase for another provider" do
      item = ChatModelSwitchReplaySpec.answer_item("xai", ChatModelSwitchReplaySpec::XAI,
        ChatModelSwitchReplaySpec.answered_by("openai"))

      item.as_h.has_key?("phase").should be_false
    end
  end
end
