# ported from spec/ruby_llm/chat_fallback_reply_spec.rb @ ruby_llm 2.2.3.
# ruby_llm falls back from a stubbed OpenAI chat to a stubbed Anthropic one;
# here the chat model is "fake-1" of the fake provider on a local server, and
# the fallback "scripted-2" of the scripted provider, whose reply names no
# model. Not ported: the "with a chat record" examples (ActiveRecord).

require "./spec_helper"
require "./support/chat_helpers"

module ChatFallbackReplySpec
  def self.answer(content : String = "done") : CrystalLLM::Message
    CrystalLLM::Message.new(role: :assistant, content: content, input_tokens: 1, output_tokens: 1)
  end
end

describe CrystalLLM::Chat do
  it "names the fallback model and provider on the reply it wrote" do
    ChatSpec.with_server(FakeLLM.error(429, "busy")) do
      CrystalLLM.config.max_retries = 0
      ChatSpec.script(ChatFallbackReplySpec.answer("stand-in"))
      chat = CrystalLLM::Chat.new(model: "fake-1").with_fallbacks("scripted-2")

      reply = chat.ask("Hi")

      reply.content.should eq("stand-in")
      reply.model_id.should eq("scripted-2")
      reply.provider.should eq("scripted")
    end
  end

  it "names the provider of a reply the chat model wrote" do
    ChatSpec.script(ChatFallbackReplySpec.answer)
    chat = CrystalLLM::Chat.new(model: "scripted-1").with_fallbacks("fake-2")

    reply = chat.ask("Hi")

    reply.provider.should eq("scripted")
    CrystalLLM::Message.new(reply.to_h).provider.should eq("scripted")
    CrystalLLM::Message.new(reply.to_h).stood_in?.should be_false
  end
end
