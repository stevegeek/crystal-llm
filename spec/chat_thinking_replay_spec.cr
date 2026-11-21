require "./spec_helper"
require "./support/chat_helpers"

# ported from spec/ruby_llm/chat_thinking_replay_spec.rb @ ruby_llm 2.2.3
# Three examples that move a chat from Anthropic or Gemini to OpenAI start
# the chat on OpenAI instead, as the Anthropic and Gemini ports are not
# ready: what they check is how OpenAI replays a message another provider
# produced ("drops Anthropic thinking when the chat moves to OpenAI",
# "drops Anthropic server tool blocks when the chat moves to OpenAI",
# "leaves the transcript untouched").
# Not ported:
# - waits on Anthropic port: "drops a Gemini thought signature when the
#   chat moves to Anthropic", "drops the signature of a model the registry
#   does not list", "drops the interaction a Gemini answer carries when the
#   chat moves to Anthropic", "keeps the server tool blocks of the provider
#   that produced them", "keeps thinking for the provider that produced it",
#   "sends Claude no thinking whose producer is unknown", "keeps the
#   thinking blocks of a Claude answer whose producer is unknown", and
#   "drops native Anthropic thinking blocks when the chat moves to Vertex
#   AI" (also Vertex AI).
# - waits on Gemini port: "sends generateContent the answer of an
#   Interactions turn, not the interaction", "drops Gemini tool call thought
#   signatures when the chat moves to a Chat Completions provider", "signs a
#   call another provider made with the placeholder Gemini documents",
#   "sends Gemini no answer signature whose producer is unknown", and "sends
#   Gemini back the answer signature it produced".
# - waits on OpenRouter port: "does not guess the producer from a model id
#   several providers serve".
module ChatThinkingReplaySpec
  ANTHROPIC = "claude-haiku-4-5"
  GEMINI    = "gemini-3.5-flash"
  OPENAI    = "gpt-5.6-luna"

  def self.produced_by(provider : String, model : String, thinking : CrystalLLM::Thinking? = nil, *,
                       raw_content : JSON::Any? = nil) : CrystalLLM::Message
    entry = CrystalLLM::Accounting::Usage::Entry.new(operation: :chat, provider: provider, model: model,
      status: :succeeded)
    CrystalLLM::Message.new(role: :assistant, content: "Done.", model: model, thinking: thinking,
      usage_entries: [entry], raw_content: raw_content)
  end

  def self.replay(chat : CrystalLLM::Chat, message : CrystalLLM::Message) : Hash(String, JSON::Any)
    chat.add_message(role: :user, content: "Hi")
    chat.add_message(message)
    chat.add_message(role: :user, content: "And now?")
    chat.render
  end

  def self.openai_chat : CrystalLLM::Chat
    CrystalLLM::Provider.register(:openai, CrystalLLM::Providers::OpenAI)
    CrystalLLM.config.openai_api_key = "test-key"
    CrystalLLM.chat(model: OPENAI, provider: :openai)
  end
end

describe CrystalLLM::Chat do
  it "drops Anthropic thinking when the chat moves to OpenAI" do
    thinking = CrystalLLM::Thinking.build(text: "Let me think.", signature: "anthropic-signature")
    message = ChatThinkingReplaySpec.produced_by("anthropic", ChatThinkingReplaySpec::ANTHROPIC, thinking)

    payload = ChatThinkingReplaySpec.replay(ChatThinkingReplaySpec.openai_chat, message)

    payload["input"].as_a.map { |item| item["type"]? }.should_not contain(JSON::Any.new("reasoning"))
    payload["input"][1]["role"].should eq("assistant")
  end

  it "drops Anthropic server tool blocks when the chat moves to OpenAI" do
    blocks = JSON.parse(<<-JSON)
      [
        {"type": "server_tool_use", "id": "srvtoolu_1", "name": "web_search", "input": {"query": "Ruby"}},
        {"type": "web_search_tool_result", "tool_use_id": "srvtoolu_1", "content": []},
        {"type": "text", "text": "Done."}
      ]
      JSON
    message = ChatThinkingReplaySpec.produced_by("anthropic", ChatThinkingReplaySpec::ANTHROPIC,
      raw_content: blocks)

    payload = ChatThinkingReplaySpec.replay(ChatThinkingReplaySpec.openai_chat, message)

    payload["input"][1].should eq(JSON.parse(%({"role": "assistant", "content": [{"type": "output_text", "text": "Done."}]})))
  end

  it "sends the Responses API no reasoning whose producer is unknown" do
    message = CrystalLLM::Message.new(role: :assistant, content: "Done.", model: ChatThinkingReplaySpec::ANTHROPIC,
      thinking: CrystalLLM::Thinking.build(text: "Adding.", signature: "anthropic-signature"))

    payload = ChatThinkingReplaySpec.replay(ChatThinkingReplaySpec.openai_chat, message)

    payload["input"][1].should eq(JSON.parse(%({"role": "assistant", "content": [{"type": "output_text", "text": "Done."}]})))
  end

  it "sends the Responses API back the reasoning it produced" do
    message = ChatThinkingReplaySpec.produced_by("openai", ChatThinkingReplaySpec::OPENAI,
      CrystalLLM::Thinking.build(signature: "openai-encrypted-content"))

    payload = ChatThinkingReplaySpec.replay(ChatThinkingReplaySpec.openai_chat, message)

    payload["input"][1].should eq(JSON.parse(%({"type": "reasoning", "summary": [], "encrypted_content": "openai-encrypted-content"})))
  end

  it "leaves the transcript untouched" do
    message = ChatThinkingReplaySpec.produced_by("gemini", ChatThinkingReplaySpec::GEMINI,
      CrystalLLM::Thinking.build(signature: "gemini-signature"))
    chat = ChatThinkingReplaySpec.openai_chat

    ChatThinkingReplaySpec.replay(chat, message)

    chat.messages[1].thinking.not_nil!.signature.should eq("gemini-signature")
  end
end
