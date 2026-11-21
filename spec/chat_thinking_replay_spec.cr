# ported from spec/ruby_llm/chat_thinking_replay_spec.rb @ ruby_llm 2.2.3
# Every example is ported.

require "./spec_helper"
require "./support/chat_helpers"

module ChatThinkingReplaySpec
  ANTHROPIC  = "claude-haiku-4-5"
  GEMINI     = "gemini-2.5-flash"
  GEMINI_MCP = "gemini-3.8-flash"
  OPENAI     = "gpt-5.6-luna"
  DEEPSEEK   = "deepseek-v4-flash"
  OPENROUTER = "claude-haiku-4-5"

  DONE = %({"role": "assistant", "content": [{"type": "text", "text": "Done."}]})

  def self.produced_by(provider : String, model : String, thinking : CrystalLLM::Thinking? = nil, *,
                       raw_content : JSON::Any? = nil, raw_reasoning : JSON::Any? = nil,
                       tool_calls = nil) : CrystalLLM::Message
    entry = CrystalLLM::Accounting::Usage::Entry.new(operation: :chat, provider: provider, model: model,
      status: :succeeded)
    CrystalLLM::Message.new(role: :assistant, content: "Done.", model: model, thinking: thinking,
      usage_entries: [entry], raw_content: raw_content, raw_reasoning: raw_reasoning, tool_calls: tool_calls)
  end

  def self.replay(chat : CrystalLLM::Chat, message : CrystalLLM::Message) : Hash(String, JSON::Any)
    chat.add_message(role: :user, content: "Hi")
    chat.add_message(message)
    chat.add_message(role: :user, content: "And now?")
    chat.render
  end

  # Registers every provider these examples chat on and gives each
  # credentials, as ruby_llm's configured context does.
  def self.configure : Nil
    config = CrystalLLM.config
    CrystalLLM::Provider.register(:openai, CrystalLLM::Providers::OpenAI)
    CrystalLLM::Provider.register(:anthropic, CrystalLLM::Providers::Anthropic)
    CrystalLLM::Provider.register(:gemini, CrystalLLM::Providers::Gemini)
    CrystalLLM::Provider.register(:vertexai, CrystalLLM::Providers::VertexAI)
    CrystalLLM::Provider.register(:deepseek, CrystalLLM::Providers::DeepSeek)
    CrystalLLM::Provider.register(:openrouter, CrystalLLM::Providers::OpenRouter)
    config.openai_api_key = "test-key"
    config.anthropic_api_key = "test-key"
    config.gemini_api_key = "test-key"
    config.vertexai_project_id = "test-project"
    config.vertexai_location = "us-central1"
    config.deepseek_api_key = "test-key"
    config.openrouter_api_key = "test-key"
  end

  def self.chat(model : String, provider : Symbol, *, protocol : Symbol? = nil) : CrystalLLM::Chat
    configure
    CrystalLLM.chat(model: model, provider: provider, protocol: protocol)
  end

  def self.j(text : String) : JSON::Any
    JSON.parse(text)
  end
end

describe CrystalLLM::Chat do
  it "drops a Gemini thought signature when the chat moves to Anthropic" do
    message = ChatThinkingReplaySpec.produced_by("gemini", ChatThinkingReplaySpec::GEMINI,
      CrystalLLM::Thinking.build(signature: "gemini-signature"))
    chat = ChatThinkingReplaySpec.chat(ChatThinkingReplaySpec::GEMINI, :gemini)

    payload = ChatThinkingReplaySpec.replay(chat.with_model(ChatThinkingReplaySpec::ANTHROPIC, provider: :anthropic),
      message)

    payload["messages"][1].should eq(ChatThinkingReplaySpec.j(ChatThinkingReplaySpec::DONE))
  end

  it "drops Anthropic thinking when the chat moves to OpenAI" do
    thinking = CrystalLLM::Thinking.build(text: "Let me think.", signature: "anthropic-signature")
    message = ChatThinkingReplaySpec.produced_by("anthropic", ChatThinkingReplaySpec::ANTHROPIC, thinking)
    chat = ChatThinkingReplaySpec.chat(ChatThinkingReplaySpec::ANTHROPIC, :anthropic)

    payload = ChatThinkingReplaySpec.replay(chat.with_model(ChatThinkingReplaySpec::OPENAI, provider: :openai),
      message)

    payload["input"].as_a.map { |item| item["type"]? }.should_not contain(JSON::Any.new("reasoning"))
    payload["input"][1]["role"].should eq("assistant")
  end

  it "drops the signature of a model the registry does not list" do
    message = ChatThinkingReplaySpec.produced_by("gemini", "private-gemini",
      CrystalLLM::Thinking.build(signature: "gemini-signature"))
    chat = ChatThinkingReplaySpec.chat(ChatThinkingReplaySpec::ANTHROPIC, :anthropic)

    payload = ChatThinkingReplaySpec.replay(chat, message)

    payload["messages"][1].should eq(ChatThinkingReplaySpec.j(ChatThinkingReplaySpec::DONE))
  end

  it "drops native Anthropic thinking blocks when the chat moves to Vertex AI" do
    blocks = ChatThinkingReplaySpec.j(%([{"type": "thinking", "thinking": "Let me think.", "signature": "anthropic-signature"}]))
    message = ChatThinkingReplaySpec.produced_by("anthropic", ChatThinkingReplaySpec::ANTHROPIC,
      raw_reasoning: JSON::Any.new({"anthropic" => blocks}))
    chat = ChatThinkingReplaySpec.chat(ChatThinkingReplaySpec::ANTHROPIC, :anthropic)

    payload = ChatThinkingReplaySpec.replay(chat.with_model(ChatThinkingReplaySpec::ANTHROPIC, provider: :vertexai),
      message)

    payload["messages"][1].should eq(ChatThinkingReplaySpec.j(ChatThinkingReplaySpec::DONE))
  end

  it "drops the interaction a Gemini answer carries when the chat moves to Anthropic" do
    state = ChatThinkingReplaySpec.j(<<-JSON)
      {"response": {"object": "interaction", "status": "completed",
                    "steps": [{"type": "model_output", "content": [{"type": "text", "text": "Done."}]}]}}
      JSON
    message = ChatThinkingReplaySpec.produced_by("gemini", ChatThinkingReplaySpec::GEMINI_MCP, raw_content: state)
    chat = ChatThinkingReplaySpec.chat(ChatThinkingReplaySpec::GEMINI_MCP, :gemini, protocol: :interactions)

    payload = ChatThinkingReplaySpec.replay(chat.with_model(ChatThinkingReplaySpec::ANTHROPIC, provider: :anthropic),
      message)

    payload["messages"][1].should eq(ChatThinkingReplaySpec.j(ChatThinkingReplaySpec::DONE))
  end

  it "sends generateContent the answer of an Interactions turn, not the interaction" do
    state = ChatThinkingReplaySpec.j(%({"response": {"object": "interaction", "status": "completed", "steps": []}}))
    message = ChatThinkingReplaySpec.produced_by("gemini", ChatThinkingReplaySpec::GEMINI_MCP, raw_content: state)
    chat = ChatThinkingReplaySpec.chat(ChatThinkingReplaySpec::GEMINI_MCP, :gemini, protocol: :interactions)

    payload = ChatThinkingReplaySpec.replay(chat.with_model(ChatThinkingReplaySpec::GEMINI_MCP, provider: :gemini),
      message)

    payload["contents"][1].should eq(ChatThinkingReplaySpec.j(%({"role": "model", "parts": [{"text": "Done."}]})))
  end

  it "drops Anthropic server tool blocks when the chat moves to OpenAI" do
    blocks = ChatThinkingReplaySpec.j(<<-JSON)
      [
        {"type": "server_tool_use", "id": "srvtoolu_1", "name": "web_search", "input": {"query": "Ruby"}},
        {"type": "web_search_tool_result", "tool_use_id": "srvtoolu_1", "content": []},
        {"type": "text", "text": "Done."}
      ]
      JSON
    message = ChatThinkingReplaySpec.produced_by("anthropic", ChatThinkingReplaySpec::ANTHROPIC, raw_content: blocks)
    chat = ChatThinkingReplaySpec.chat(ChatThinkingReplaySpec::ANTHROPIC, :anthropic)

    payload = ChatThinkingReplaySpec.replay(chat.with_model(ChatThinkingReplaySpec::OPENAI, provider: :openai),
      message)

    payload["input"][1].should eq(ChatThinkingReplaySpec.j(%({"role": "assistant", "content": [{"type": "output_text", "text": "Done."}]})))
  end

  it "keeps the server tool blocks of the provider that produced them" do
    blocks = ChatThinkingReplaySpec.j(<<-JSON)
      [{"type": "server_tool_use", "id": "srvtoolu_1", "name": "web_search", "input": {}},
       {"type": "text", "text": "Done."}]
      JSON
    message = ChatThinkingReplaySpec.produced_by("anthropic", ChatThinkingReplaySpec::ANTHROPIC, raw_content: blocks)
    chat = ChatThinkingReplaySpec.chat(ChatThinkingReplaySpec::ANTHROPIC, :anthropic)

    payload = ChatThinkingReplaySpec.replay(chat, message)

    payload["messages"][1].should eq(JSON::Any.new({"role" => JSON::Any.new("assistant"), "content" => blocks}))
  end

  it "drops Gemini tool call thought signatures when the chat moves to a Chat Completions provider" do
    call = CrystalLLM::ToolCall.new(id: "call-1", name: "lookup", thought_signature: "gemini-signature")
    message = ChatThinkingReplaySpec.produced_by("gemini", ChatThinkingReplaySpec::GEMINI,
      tool_calls: {"call-1" => call})
    chat = ChatThinkingReplaySpec.chat(ChatThinkingReplaySpec::GEMINI, :gemini)
    chat.add_message(role: :user, content: "Hi")
    chat.add_message(message)
    chat.add_message(role: :tool, content: "Found it.", tool_call_id: "call-1")

    chat.render["contents"][1]["parts"].as_a.any? { |part| part["thoughtSignature"]? == "gemini-signature" }
      .should be_true
    payload = chat.with_model(ChatThinkingReplaySpec::DEEPSEEK, provider: :deepseek).render

    payload["messages"][1]["tool_calls"][0].as_h.has_key?("extra_content").should be_false
    message.tool_calls["call-1"].not_nil!.thought_signature.should eq("gemini-signature")
  end

  it "signs a call another provider made with the placeholder Gemini documents" do
    call = CrystalLLM::ToolCall.new(id: "call-1", name: "lookup")
    thinking = CrystalLLM::Thinking.build(signature: "openai-encrypted-content")
    message = ChatThinkingReplaySpec.produced_by("openai", ChatThinkingReplaySpec::OPENAI, thinking,
      tool_calls: {"call-1" => call})
    chat = ChatThinkingReplaySpec.chat(ChatThinkingReplaySpec::OPENAI, :openai)
    chat.add_message(role: :user, content: "Hi")
    chat.add_message(message)
    chat.add_message(role: :tool, content: "Found it.", tool_call_id: "call-1")

    payload = chat.with_model(ChatThinkingReplaySpec::GEMINI, provider: :gemini).render

    payload["contents"][1]["parts"].should eq(ChatThinkingReplaySpec.j(<<-JSON))
      [{"text": "Done."},
       {"functionCall": {"name": "lookup", "args": {}}, "thoughtSignature": "skip_thought_signature_validator"}]
      JSON
  end

  it "sends Gemini no answer signature whose producer is unknown" do
    message = CrystalLLM::Message.new(role: :assistant, content: "Done.", model: ChatThinkingReplaySpec::OPENAI,
      thinking: CrystalLLM::Thinking.build(signature: "openai-encrypted-content"))
    chat = ChatThinkingReplaySpec.chat(ChatThinkingReplaySpec::GEMINI, :gemini)

    payload = ChatThinkingReplaySpec.replay(chat, message)

    payload["contents"][1]["parts"].should eq(ChatThinkingReplaySpec.j(%([{"text": "Done."}])))
  end

  it "sends Gemini back the answer signature it produced" do
    message = ChatThinkingReplaySpec.produced_by("gemini", ChatThinkingReplaySpec::GEMINI,
      CrystalLLM::Thinking.build(signature: "gemini-signature"))
    chat = ChatThinkingReplaySpec.chat(ChatThinkingReplaySpec::GEMINI, :gemini)

    payload = ChatThinkingReplaySpec.replay(chat, message)

    payload["contents"][1]["parts"].should eq(ChatThinkingReplaySpec.j(%([{"text": "Done.", "thoughtSignature": "gemini-signature"}])))
  end

  it "sends the Responses API no reasoning whose producer is unknown" do
    message = CrystalLLM::Message.new(role: :assistant, content: "Done.", model: ChatThinkingReplaySpec::ANTHROPIC,
      thinking: CrystalLLM::Thinking.build(text: "Adding.", signature: "anthropic-signature"))
    chat = ChatThinkingReplaySpec.chat(ChatThinkingReplaySpec::OPENAI, :openai)

    payload = ChatThinkingReplaySpec.replay(chat, message)

    payload["input"][1].should eq(ChatThinkingReplaySpec.j(%({"role": "assistant", "content": [{"type": "output_text", "text": "Done."}]})))
  end

  it "sends the Responses API back the reasoning it produced" do
    message = ChatThinkingReplaySpec.produced_by("openai", ChatThinkingReplaySpec::OPENAI,
      CrystalLLM::Thinking.build(signature: "openai-encrypted-content"))
    chat = ChatThinkingReplaySpec.chat(ChatThinkingReplaySpec::OPENAI, :openai)

    payload = ChatThinkingReplaySpec.replay(chat, message)

    payload["input"][1].should eq(ChatThinkingReplaySpec.j(%({"type": "reasoning", "summary": [], "encrypted_content": "openai-encrypted-content"})))
  end

  it "keeps thinking for the provider that produced it" do
    thinking = CrystalLLM::Thinking.build(text: "Let me think.", signature: "anthropic-signature")
    message = ChatThinkingReplaySpec.produced_by("anthropic", ChatThinkingReplaySpec::ANTHROPIC, thinking)
    chat = ChatThinkingReplaySpec.chat(ChatThinkingReplaySpec::ANTHROPIC, :anthropic)

    payload = ChatThinkingReplaySpec.replay(chat, message)

    payload["messages"][1]["content"][0].should eq(ChatThinkingReplaySpec.j(%({"type": "thinking", "thinking": "Let me think.", "signature": "anthropic-signature"})))
  end

  it "sends Claude no thinking whose producer is unknown" do
    message = CrystalLLM::Message.new(role: :assistant, content: "Done.",
      thinking: CrystalLLM::Thinking.build(text: "Adding.", signature: "gemini-signature"))
    chat = ChatThinkingReplaySpec.chat(ChatThinkingReplaySpec::ANTHROPIC, :anthropic)

    payload = ChatThinkingReplaySpec.replay(chat, message)

    payload["messages"][1].should eq(ChatThinkingReplaySpec.j(ChatThinkingReplaySpec::DONE))
  end

  it "keeps the thinking blocks of a Claude answer whose producer is unknown" do
    blocks = ChatThinkingReplaySpec.j(%([{"type": "thinking", "thinking": "Let me think.", "signature": "anthropic-signature"}]))
    message = CrystalLLM::Message.new(role: :assistant, content: "Done.",
      raw_reasoning: JSON::Any.new({"anthropic" => blocks}))
    chat = ChatThinkingReplaySpec.chat(ChatThinkingReplaySpec::ANTHROPIC, :anthropic)

    payload = ChatThinkingReplaySpec.replay(chat, message)

    payload["messages"][1]["content"][0].should eq(blocks[0])
  end

  it "does not guess the producer from a model id several providers serve" do
    message = ChatThinkingReplaySpec.produced_by("openrouter", ChatThinkingReplaySpec::ANTHROPIC,
      CrystalLLM::Thinking.build(signature: "signature"))
    chat = ChatThinkingReplaySpec.chat(ChatThinkingReplaySpec::OPENROUTER, :openrouter)

    payload = ChatThinkingReplaySpec.replay(chat, message)

    payload["messages"][1]["reasoning_details"].should eq(ChatThinkingReplaySpec.j(%([{"type": "reasoning.encrypted", "data": "signature"}])))
  end

  it "leaves the transcript untouched" do
    message = ChatThinkingReplaySpec.produced_by("gemini", ChatThinkingReplaySpec::GEMINI,
      CrystalLLM::Thinking.build(signature: "gemini-signature"))
    chat = ChatThinkingReplaySpec.chat(ChatThinkingReplaySpec::GEMINI, :gemini)

    ChatThinkingReplaySpec.replay(chat.with_model(ChatThinkingReplaySpec::ANTHROPIC, provider: :anthropic), message)

    chat.messages[1].thinking.not_nil!.signature.should eq("gemini-signature")
  end
end
