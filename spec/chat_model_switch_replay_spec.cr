require "./spec_helper"
require "./support/chat_helpers"

# ported from spec/ruby_llm/chat_model_switch_replay_spec.rb @ ruby_llm 2.2.3
# "drops the phase for another provider" chats on another service that
# speaks the Responses wire format, where upstream chats on xAI.
# Not ported: "replays the reasoning of another model on the same provider
# without it" and "replays reasoning to the model that produced it", which
# render through Bedrock Converse (waits on the Bedrock port).
module ChatModelSwitchReplaySpec
  # Another service on the Responses wire format.
  class Other < CrystalLLM::Provider
    protocol :responses, CrystalLLM::Protocols::Responses

    def api_base : String
      "http://127.0.0.1:9/v1"
    end

    def headers : Hash(String, String)
      {} of String => String
    end
  end

  def self.answered_by(provider : String) : CrystalLLM::Message
    entry = CrystalLLM::Accounting::Usage::Entry.new(operation: :chat, provider: provider, model: "gpt-5.4",
      status: :succeeded)
    CrystalLLM::Message.new(role: :assistant, content: "Done.", phase: "final_answer", usage_entries: [entry])
  end

  def self.answer_item(provider : String, model : String, message : CrystalLLM::Message) : JSON::Any
    ChatSpec.configure
    CrystalLLM::Provider.register(:openai, CrystalLLM::Providers::OpenAI)
    CrystalLLM::Provider.register(:otherai, Other)
    CrystalLLM.config.openai_api_key = "test-key"
    chat = CrystalLLM.chat(model: model, provider: provider, assume_model_exists: true)
    chat.add_message(role: :user, content: "Hi")
    chat.add_message(message)
    chat.add_message(role: :user, content: "And now?")
    chat.render["input"][1]
  end
end

describe CrystalLLM::Chat do
  context "with an OpenAI Responses answer" do
    it "sends the phase back to the model that produced it" do
      ChatModelSwitchReplaySpec.answer_item("openai", "gpt-5.4", ChatModelSwitchReplaySpec.answered_by("openai"))["phase"]?
        .should eq("final_answer")
    end

    it "drops the phase for another provider" do
      item = ChatModelSwitchReplaySpec.answer_item("otherai", "other-model",
        ChatModelSwitchReplaySpec.answered_by("openai"))

      item["role"]?.should eq("assistant")
      item.as_h.has_key?("phase").should be_false
    end
  end
end
