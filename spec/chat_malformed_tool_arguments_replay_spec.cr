require "./spec_helper"
require "./support/chat_helpers"

# ported from spec/ruby_llm/chat_malformed_tool_arguments_replay_spec.rb @
# ruby_llm 2.2.3
module ChatMalformedToolArgumentsReplaySpec
  OPENAI    = "gpt-5.6-luna"
  MALFORMED = %({"path":"zzq)

  # The chat model ruby_llm's specs test each provider with.
  MODELS = {
    "anthropic" => "claude-haiku-4-5",
    "bedrock"   => "amazon.nova-2-lite-v1:0",
    "cohere"    => "command-a-03-2025",
    "gemini"    => "gemini-2.5-flash",
    "mistral"   => "mistral-small-latest",
    "openai"    => OPENAI,
  }

  class Echo < CrystalLLM::Tool
    description "Echoes its input"

    def name : String
      "echo"
    end

    def execute
      "echo"
    end
  end

  def self.configure : Nil
    CrystalLLM::Provider.register(:openai, CrystalLLM::Providers::OpenAI)
    CrystalLLM::Provider.register(:anthropic, CrystalLLM::Providers::Anthropic)
    CrystalLLM::Provider.register(:bedrock, CrystalLLM::Providers::Bedrock)
    CrystalLLM::Provider.register(:cohere, CrystalLLM::Providers::Cohere)
    CrystalLLM::Provider.register(:gemini, CrystalLLM::Providers::Gemini)
    CrystalLLM::Provider.register(:mistral, CrystalLLM::Providers::Mistral)
    config = CrystalLLM.config
    config.openai_api_key = "test-key"
    config.anthropic_api_key = "test-key"
    config.bedrock_api_key = "test-key"
    config.bedrock_secret_key = "test-secret"
    config.bedrock_region = "us-east-1"
    config.cohere_api_key = "test-key"
    config.gemini_api_key = "test-key"
    config.mistral_api_key = "test-key"
  end

  def self.render(model : String, *, provider : String, protocol : String? = nil,
                  raw_content : JSON::Any? = nil) : String
    configure
    call = CrystalLLM::ToolCall.new(id: "call_1", name: "echo", malformed_arguments: MALFORMED)
    chat = CrystalLLM.chat(model: model, provider: provider, protocol: protocol, assume_model_exists: true)
      .with_tools(Echo)
    chat.add_message(role: :user, content: "List the files")
    chat.add_message(CrystalLLM::Message.new(role: :assistant, content: nil, tool_calls: [call],
      raw_content: raw_content))
    chat.add_message(role: :tool, content: %({"error":"Try again"}), tool_call_id: "call_1")
    chat.render.to_json
  end

  def self.merged(item : JSON::Any, **changes) : JSON::Any
    hash = item.as_h.dup
    changes.each { |key, value| hash[key.to_s] = JSON::Any.new(value) }
    JSON::Any.new(hash)
  end
end

describe CrystalLLM::Chat do
  {
    "Anthropic"             => {"anthropic", nil},
    "Chat Completions"      => {"openai", "chat_completions"},
    "Cohere"                => {"cohere", nil},
    "Converse"              => {"bedrock", nil},
    "Gemini"                => {"gemini", nil},
    "Interactions"          => {"gemini", "interactions"},
    "Mistral Conversations" => {"mistral", "conversations"},
    "Responses"             => {"openai", "responses"},
  }.each do |name, (provider, protocol)|
    it "replays a call with malformed arguments to #{name} with empty arguments" do
      payload = ChatMalformedToolArgumentsReplaySpec.render(ChatMalformedToolArgumentsReplaySpec::MODELS[provider],
        provider: provider, protocol: protocol)

      payload.should contain(%("name":"echo"))
      payload.should_not contain("zzq")
    end
  end

  it "replays Chat Completions arguments as an empty JSON object" do
    payload = JSON.parse(ChatMalformedToolArgumentsReplaySpec.render(ChatMalformedToolArgumentsReplaySpec::OPENAI,
      provider: "openai", protocol: "chat_completions"))

    payload["messages"][1]["tool_calls"][0]["function"]["arguments"].should eq("{}")
  end

  context "with provider content kept for replay" do
    it "empties the arguments of a Responses function call item" do
      raw = JSON.parse(%([{"type": "function_call", "call_id": "call_1", "name": "echo", "arguments": #{ChatMalformedToolArgumentsReplaySpec::MALFORMED.to_json}}]))
      payload = JSON.parse(ChatMalformedToolArgumentsReplaySpec.render(ChatMalformedToolArgumentsReplaySpec::OPENAI,
        provider: "openai", protocol: "responses", raw_content: raw))

      payload["input"][1].should eq(ChatMalformedToolArgumentsReplaySpec.merged(raw[0], arguments: "{}"))
    end

    it "empties the arguments of a retained Responses approval request" do
      ChatMalformedToolArgumentsReplaySpec.configure
      call = CrystalLLM::ToolCall.new(id: "mcpr_1", name: "deploy", malformed_arguments: %({"env":"zzq), remote: true)
      raw = JSON.parse(%([{"type": "mcp_approval_request", "id": "mcpr_1", "name": "deploy", "server_label": "ops", "arguments": "{\\"env\\":\\"zzq"}]))
      chat = CrystalLLM.chat(model: ChatMalformedToolArgumentsReplaySpec::OPENAI, provider: :openai)
      chat.add_message(role: :user, content: "Deploy")
      chat.add_message(CrystalLLM::Message.new(role: :assistant, content: nil, tool_calls: [call], raw_content: raw))

      JSON.parse(chat.render.to_json)["input"][1].should eq(
        ChatMalformedToolArgumentsReplaySpec.merged(raw[0], arguments: "{}"))
    end

    it "empties the input of an Anthropic tool use block" do
      raw = JSON.parse(%([{"type": "tool_use", "id": "call_1", "name": "echo", "input": "zzq"}]))
      payload = JSON.parse(ChatMalformedToolArgumentsReplaySpec.render(
        ChatMalformedToolArgumentsReplaySpec::MODELS["anthropic"], provider: "anthropic", raw_content: raw))

      payload["messages"][1]["content"].should eq(JSON::Any.new([
        ChatMalformedToolArgumentsReplaySpec.merged(raw[0], input: {} of String => JSON::Any),
      ]))
    end

    it "empties the arguments of a Mistral conversation function call entry" do
      raw = JSON.parse(%([{"type": "function.call", "tool_call_id": "call_1", "name": "echo", "arguments": #{ChatMalformedToolArgumentsReplaySpec::MALFORMED.to_json}}]))
      payload = ChatMalformedToolArgumentsReplaySpec.render(ChatMalformedToolArgumentsReplaySpec::MODELS["mistral"],
        provider: "mistral", protocol: "conversations", raw_content: raw)

      payload.should_not contain("zzq")
      JSON.parse(payload)["inputs"].as_a.should contain(ChatMalformedToolArgumentsReplaySpec.merged(raw[0], arguments: "{}"))
    end

    it "empties the arguments of a Mistral chat message tool call" do
      raw = JSON.parse(%([{"role": "assistant", "content": "", "tool_calls": [{"id": "call_1", "function": {"name": "echo", "arguments": #{ChatMalformedToolArgumentsReplaySpec::MALFORMED.to_json}}}]}]))
      payload = JSON.parse(ChatMalformedToolArgumentsReplaySpec.render(
        ChatMalformedToolArgumentsReplaySpec::MODELS["mistral"], provider: "mistral", protocol: "chat_completions",
        raw_content: raw))

      payload["messages"][1]["tool_calls"][0]["function"]["arguments"].should eq("{}")
    end

    it "empties the arguments of an Interactions function call step" do
      raw = JSON.parse(%({"response": {"object": "interaction", "steps": [{"type": "function_call", "id": "call_1", "name": "echo", "arguments": "zzq"}]}}))
      payload = ChatMalformedToolArgumentsReplaySpec.render(ChatMalformedToolArgumentsReplaySpec::MODELS["gemini"],
        provider: "gemini", protocol: "interactions", raw_content: raw)

      payload.should contain("call_1")
      payload.should_not contain("zzq")
    end
  end
end
