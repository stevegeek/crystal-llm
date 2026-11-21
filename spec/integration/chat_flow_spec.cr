# Crystal-only: offline end-to-end chat flows through the OpenAI provider.

require "../spec_helper"
require "../support/openai_provider"

# Offline integration flows: the whole chat path, `Chat#ask` -> Provider ->
# Protocol -> transport -> Message, through the real OpenAI provider and a
# local server. (The 1.16 suite also ran one Anthropic flow; the Anthropic
# provider's own specs cover that wire format.)
module ChatFlowSpec
  class_property words = [] of String

  class FlowEcho < CrystalLLM::Tool
    description "Echoes a word"

    def self.tool_name : String
      "flow_echo"
    end

    def execute(word : String)
      ChatFlowSpec.words << word
      "echo: #{word}"
    end
  end

  def self.text(content : String)
    FakeLLM.json({model: "gpt-4o", choices: [{message: {role: "assistant", content: content}, finish_reason: "stop"}],
                  usage: {prompt_tokens: 11, completion_tokens: 7}})
  end

  def self.tool_call(id : String, name : String, arguments : String)
    FakeLLM.json({model: "gpt-4o", choices: [{message: {role: "assistant", content: nil,
                                                        tool_calls: [{id: id, type: "function", function: {name: name, arguments: arguments}}]},
                                              finish_reason: "tool_calls"}],
                  usage: {prompt_tokens: 5, completion_tokens: 3}})
  end

  # Runs a server answering with *replies* and yields a chat on gpt-4o over
  # Chat Completions, configured for it.
  def self.with_chat(*replies : FakeLLM::Reply, & : CrystalLLM::Chat, Array(TransportSpec::Request) ->) : Nil
    OpenAISpec.with_base(replies.to_a) do |base, requests|
      CrystalLLM::Provider.register(:openai, CrystalLLM::Providers::OpenAI)
      context = CrystalLLM::Context.new(OpenAISpec.config("#{base}/v1"))
      yield context.chat(model: "gpt-4o", provider: :openai, protocol: :chat_completions), requests
    end
  end
end

describe "offline chat flow (integration)" do
  it "returns an assistant Message with the content and tokens" do
    ChatFlowSpec.with_chat(ChatFlowSpec.text("hello from the server")) do |chat, requests|
      response = chat.ask("hi")

      {response.role, response.content, response.tokens.input, response.tokens.output}
        .should eq({"assistant", "hello from the server", 11, 7})
      requests.size.should eq(1)
      requests.first.resource.should eq("/v1/chat/completions")
      sent = JSON.parse(requests.first.body)
      sent["model"].should eq("gpt-4o")
      sent["messages"][0]["role"].should eq("user")
    end
  end

  it "executes a registered tool, then completes again for the final answer" do
    ChatFlowSpec.words.clear
    ChatFlowSpec.with_chat(ChatFlowSpec.tool_call("call_1", "flow_echo", %({"word":"pong"})),
      ChatFlowSpec.text("the tool said pong")) do |chat, requests|
      chat.with_tools(ChatFlowSpec::FlowEcho)

      response = chat.ask("echo pong please")

      ChatFlowSpec.words.should eq(["pong"])
      response.content.should eq("the tool said pong")
      requests.size.should eq(2)
      result = chat.messages.find!(&.tool_result?)
      result.content.should eq("echo: pong")
      result.provider_call_id.should eq("call_1")
      second = JSON.parse(requests[1].body)["messages"].as_a
      second.last["role"].should eq("tool")
      second.last["tool_call_id"].should eq("call_1")
      chat.tokens.input.should eq(16)
    end
  end

  it "accumulates a streamed Message while the block observes each chunk" do
    stream = FakeLLM.stream(
      %({"choices":[{"delta":{"role":"assistant","content":"Hel"}}],"model":"gpt-4o"}),
      %({"choices":[{"delta":{"content":"lo!"}}],"model":"gpt-4o"}),
      %({"choices":[{"delta":{}}],"usage":{"prompt_tokens":3,"completion_tokens":2},"model":"gpt-4o"}))
    ChatFlowSpec.with_chat(stream) do |chat, requests|
      observed = [] of String
      final = chat.ask("stream please") { |chunk| chunk.content.try { |content| observed << content } }

      observed.should eq(["Hel", "lo!"])
      final.content.should eq("Hello!")
      final.tokens.output.should eq(2)
      JSON.parse(requests.first.body)["stream"].should eq(true)
    end
  end

  it "sends a schema as a json_schema response_format and keeps the JSON answer" do
    ChatFlowSpec.with_chat(ChatFlowSpec.text(%({"name":"Ada"}))) do |chat, requests|
      chat.with_schema({name: "person", schema: {type: "object", properties: {name: {type: "string"}},
                                                 required: ["name"]}})

      response = chat.ask("who?")

      format = JSON.parse(requests.first.body)["response_format"]
      {format["type"], format["json_schema"]["name"], format["json_schema"]["schema"]["type"]}
        .should eq({"json_schema", "person", "object"})
      response.content.should eq(%({"name":"Ada"}))
      response.parsed.should eq(JSON.parse(%({"name":"Ada"})))
    end
  end

  it "deep-merges provider options into the payload, the caller's value winning" do
    ChatFlowSpec.with_chat(ChatFlowSpec.text(%({"name":"Ada"}))) do |chat, requests|
      chat.with_schema({name: "person", schema: {type: "object"}})
      chat.with_provider_options(response_format: {type: "json_object", extra: "from_caller"})

      chat.ask("who?")

      format = JSON.parse(requests.first.body)["response_format"]
      format["type"].should eq("json_object")
      format["extra"].should eq("from_caller")
      format["json_schema"]["name"].should eq("person")
    end
  end
end
