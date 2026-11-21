require "./spec_helper"
require "./support/chat_helpers"

# ported from spec/ruby_llm/chat_thinking_spec.rb @ ruby_llm 2.2.3
# The OpenAI and Moonshot examples render through those providers; the live
# "with extended thinking" examples run against the scripted provider, and
# check the thinking the chat hands it and keeps from its answers.
# Not ported:
# - waits on Anthropic port: "uses the new model controls after switching
#   models", "uses a provider toggle before choosing an effort", "renders the
#   display option inside the Anthropic thinking config", "renders display
#   alone as adaptive thinking with the default effort", and "thinking
#   display" (live).
# - waits on Gemini port: "uses a provider toggle before inventing a token
#   budget", "maps false to a zero budget when the model uses one as its off
#   control", and "Gemini token accounting" (live).
# - waits on Bedrock port: "turns a provider toggle into the smallest budget
#   when the model needs one", "maps false to a provider toggle when the
#   model exposes one", and "Bedrock Nova 2 reasoning" (all four).
# - waits on OpenRouter port: "OpenRouter reasoning_details round-trip" (all
#   three).
# - live only, provider-specific answers with no offline counterpart:
#   "Mistral hybrid reasoning" and "DeepSeek thinking control".
module ChatThinkingSpec
  def self.openai_chat(model : String = "gpt-5.2", *, assume_model_exists : Bool = false) : CrystalLLM::Chat
    CrystalLLM::Provider.register(:openai, CrystalLLM::Providers::OpenAI)
    CrystalLLM.config.openai_api_key = "test-key"
    CrystalLLM.chat(model: model, provider: :openai, assume_model_exists: assume_model_exists)
  end

  def self.moonshot_chat(model : String = "kimi-k2.7-code") : CrystalLLM::Chat
    CrystalLLM::Provider.register(:moonshot, CrystalLLM::Providers::Moonshot)
    CrystalLLM.config.moonshot_api_key = "test-key"
    CrystalLLM.chat(model: model, provider: :moonshot)
  end

  def self.thinking_answer(content : String, thinking : String?, signature : String?) : CrystalLLM::Message
    CrystalLLM::Message.new(role: :assistant, content: content, thinking: thinking, thinking_signature: signature,
      model: "scripted-1", input_tokens: 1, output_tokens: 1)
  end
end

describe CrystalLLM::Chat do
  describe "#with_thinking" do
    it "uses the registered model controls without options" do
      payload = ChatThinkingSpec.openai_chat.with_thinking.render

      payload.dig("reasoning", "effort").should eq("medium")
    end

    it "sends the registered off control with false" do
      payload = ChatThinkingSpec.openai_chat.with_thinking(false).render

      payload.dig("reasoning", "effort").should eq("none")
    end

    it "does not add controls for an always-thinking model" do
      payload = ChatThinkingSpec.moonshot_chat.with_thinking.render

      payload.has_key?("thinking").should be_false
      payload.has_key?("reasoning_effort").should be_false
    end

    it "raises when the registry has no controls for the model" do
      chat = ChatThinkingSpec.openai_chat("private-reasoner", assume_model_exists: true).with_thinking

      expect_raises(ArgumentError, /does not know how to enable thinking/) { chat.render }
    end

    it "raises when the registry has no off control for the model" do
      chat = ChatThinkingSpec.moonshot_chat.with_thinking(false)

      expect_raises(ArgumentError, /does not know how to disable thinking/) { chat.render }
    end

    it "reads the request back when the registry has no controls for the model" do
      chat = ChatThinkingSpec.openai_chat("private-reasoner", assume_model_exists: true)

      chat.with_thinking.thinking.should eq({"enabled" => JSON::Any.new(true)})
      chat.with_thinking(false).thinking.should eq({"enabled" => JSON::Any.new(false)})
      expect_raises(ArgumentError, /does not know how to disable thinking/) { chat.render }
    end

    it "rejects nil instead of treating it as false" do
      expect_raises(ArgumentError, /accepts false or thinking options/) { ChatSpec.chat.with_thinking(nil) }
      expect_raises(ArgumentError, /options cannot be nil/) { ChatSpec.chat.with_thinking(effort: nil) }
    end

    it "keeps explicit options independent of registry defaults" do
      chat = ChatThinkingSpec.openai_chat("private-reasoner", assume_model_exists: true)
        .with_thinking(effort: :high)

      chat.render.dig("reasoning", "effort").should eq("high")
    end

    it "passes provider-specific effort tiers through untouched" do
      payload = ChatThinkingSpec.openai_chat.with_thinking(effort: :xhigh).render

      payload.dig("reasoning", "effort").should eq("xhigh")
    end
  end

  context "with extended thinking" do
    question = "If a magic mirror shows your future self, but only if you ask a question it cannot answer " \
               "truthfully, what question do you ask to see your future, and what would the mirror reveal " \
               "about the answer it gives?"

    it "scripted/scripted-1 returns thinking when available" do
      calls = ChatSpec.script(ChatThinkingSpec.thinking_answer("A riddle.", "Consider the mirror.", "sig-1"))
      chat = ChatSpec.scripted_chat.with_thinking(effort: :medium)

      response = chat.ask(question)

      (response.content.presence || response.thinking.try(&.text)).should_not be_nil
      response.thinking.should_not be_nil
      calls.first.thinking.not_nil!.effort.should eq("medium")
    end

    it "scripted/scripted-1 streams thinking content when available" do
      reply = Proc(ChatSpec::Call, CrystalLLM::Message).new do |call|
        handler = call.on_chunk.not_nil!
        handler.call(CrystalLLM::Chunk.new(role: "assistant", content: nil, thinking: "Consider the mirror."))
        handler.call(CrystalLLM::Chunk.new(role: "assistant", content: "A riddle."))
        ChatThinkingSpec.thinking_answer("A riddle.", "Consider the mirror.", "sig-1")
      end
      ChatSpec.script(reply)
      chat = ChatSpec.scripted_chat.with_thinking(effort: :medium)

      chunks = [] of CrystalLLM::Chunk
      response = chat.ask(question) do |chunk|
        chunks << chunk
      end

      (response.content.presence || response.thinking.try(&.text)).should_not be_nil
      chunks.should_not be_empty
      chunks.any?(&.thinking).should be_true if response.thinking
    end

    it "scripted/scripted-1 preserves thinking signatures between turns when provided" do
      calls = ChatSpec.script(ChatThinkingSpec.thinking_answer("8", "Adding.", "sig-1"),
        ChatThinkingSpec.thinking_answer("16", "Doubling.", "sig-2"))
      chat = ChatSpec.scripted_chat.with_thinking(budget: 1024)

      first = chat.ask("What is 5 + 3?")
      signature = first.thinking.try(&.signature)

      second = chat.ask("Now multiply that by 2")
      (second.content.presence || second.thinking.try(&.text)).should_not be_nil

      signature.should eq("sig-1")
      second.thinking.try(&.signature).should_not be_nil
      stored_signatures = chat.messages.compact_map { |message| message.thinking.try(&.signature) }
      stored_signatures.should contain(signature)
      calls.last.messages.compact_map { |message| message.thinking.try(&.signature) }.should eq(["sig-1"])
      calls.map(&.thinking.not_nil!.budget).should eq([1024, 1024])
    end
  end
end
