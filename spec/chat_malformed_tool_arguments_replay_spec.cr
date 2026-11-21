require "./spec_helper"
require "./support/chat_helpers"

# ported from spec/ruby_llm/chat_malformed_tool_arguments_replay_spec.rb @
# ruby_llm 2.2.3
# Not ported (they wait on providers other than OpenAI): "replays a call with
# malformed arguments to Anthropic / Cohere / Converse / Gemini / Interactions
# / Mistral Conversations with empty arguments", "empties the input of an
# Anthropic tool use block", "empties the arguments of a Mistral conversation
# function call entry", "empties the arguments of a Mistral chat message tool
# call", and "empties the arguments of an Interactions function call step".
module ChatMalformedToolArgumentsReplaySpec
  OPENAI    = "gpt-5.6-luna"
  MALFORMED = %({"path":"zzq)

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
    CrystalLLM.config.openai_api_key = "test-key"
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
    "Chat Completions" => {"openai", "chat_completions"},
    "Responses"        => {"openai", "responses"},
  }.each do |name, (provider, protocol)|
    it "replays a call with malformed arguments to #{name} with empty arguments" do
      payload = ChatMalformedToolArgumentsReplaySpec.render(ChatMalformedToolArgumentsReplaySpec::OPENAI,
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
  end
end
