# ported from spec/ruby_llm/chat_tool_history_without_tools_spec.rb @ ruby_llm 2.3.0.
# The live Bedrock Converse example runs against the fake provider,
# asserting what the chat sends and answers: a history of tool calls asked
# about without declaring tools.

require "./spec_helper"
require "./support/chat_helpers"

describe CrystalLLM::Chat do
  it "answers on Bedrock Converse over a history of tool calls without declaring tools" do
    ChatSpec.with_server(FakeLLM.message("The weather tool reported 15°C and sunny.")) do |requests|
      chat = CrystalLLM.chat(model: "fake-1", provider: :fake)
      call = CrystalLLM::ToolCall.new(id: "tooluse_weather_1", name: "weather",
        arguments: {"city" => JSON::Any.new("Berlin")})
      chat.add_message(role: :user, content: "What's the weather in Berlin?")
      chat.add_message(role: :assistant, content: "", tool_calls: [call])
      chat.add_message(role: :tool, content: "15°C and sunny", tool_call_id: call.id)

      response = chat.ask("In one sentence, what did the weather tool report?")

      chat.tools.should be_empty
      response.content.not_nil!.should contain("15")
      payload = ChatSpec.payload(requests.first)
      payload["tools"]?.should be_nil
      payload["messages"].as_a.map(&.["role"].as_s).should eq(%w[user assistant tool user])
    end
  end
end
