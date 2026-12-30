# ported from spec/ruby_llm/chat_compact_spec.rb @ ruby_llm 2.3.0
# xAI's compaction endpoint answers from a local server.
# Not ported: "compacts and continues a conversation with xai / openai /
# azure / ollama", which are live.

require "./spec_helper"
require "./support/chat_helpers"

module ChatCompactSpec
  MODEL  = "grok-4.3"
  OUTPUT = %([{"type": "compaction", "id": "cmp_1", "encrypted_content": "opaque context"}])

  def self.body(output : String = OUTPUT) : String
    %({"id": "cmp_1", "object": "response.compaction", "output": #{output},
       "usage": {"input_tokens": 23, "output_tokens": 7}})
  end

  def self.json(text : String) : JSON::Any
    JSON.parse(text)
  end

  # Runs a server that answers the nth request with the nth of *bodies*
  # (the last one again once they run out), and yields a chat on xAI that
  # talks to it, and the requests it received.
  def self.with_chat(bodies : Array(String) = [body], &) : Nil
    handler = ->(context : HTTP::Server::Context, count : Int32) do
      context.response.content_type = "application/json"
      context.response.print(bodies[{count, bodies.size}.min - 1])
    end
    TransportSpec.with_server(handler) do |base, requests|
      yield chat(base), requests
    end
  end

  def self.chat(base : String) : CrystalLLM::Chat
    CrystalLLM::Provider.register(:xai, CrystalLLM::Providers::XAI)
    context = CrystalLLM.context do |config|
      config.xai_api_key = "test"
      config.xai_api_base = "#{base}/v1"
      config.max_retries = 0
    end
    context.chat(model: MODEL, provider: :xai)
  end

  def self.compactions(requests : Array(TransportSpec::Request)) : Array(TransportSpec::Request)
    requests.select(&.resource.ends_with?("/responses/compact"))
  end
end

describe CrystalLLM::Chat do
  it "keeps an unfinished answer in the transcript" do
    ChatCompactSpec.with_chat do |chat|
      chat.add_message(role: :user, content: "The project is Thimble.")
      partial = chat.add_message(CrystalLLM::Message.new(role: :assistant, content: "Partial",
        continuation: JSON::Any.new("more")))

      result = chat.compact.not_nil!

      chat.messages.last(2).should eq([partial, result])
    end
  end

  it "retains history while replacing subsequent wire context and recording usage and callbacks" do
    ChatCompactSpec.with_chat do |chat, requests|
      events = [] of String | CrystalLLM::Message
      chat.with_instructions("Remember the project.")
      chat.add_message(role: :user, content: "The project is Thimble.")
      chat.add_message(role: :assistant, content: "I will remember Thimble.")
      history = chat.messages.dup
      chat.before_message { events << "before" }
      chat.after_message { |message| events << message }

      result = chat.compact.not_nil!

      result.should be_a(CrystalLLM::Message)
      result.role.should eq("assistant")
      result.content.should eq("")
      result.finish_reason.should eq("stop")
      result.compaction?.should be_true
      result.raw_content.should eq(JSON::Any.new(ChatCompactSpec.json(ChatCompactSpec.body).as_h
        .merge({CrystalLLM::Message::COMPACTION => JSON::Any.new({} of String => JSON::Any)})))
      chat.messages.should eq(history + [result])
      events.should eq(["before", result])
      result.tokens.input.should eq(23)
      result.tokens.output.should eq(7)
      chat.tokens.input.should eq(23)
      chat.tokens.output.should eq(7)
      chat.render["input"].should eq(ChatCompactSpec.json(ChatCompactSpec::OUTPUT))
      chat.render["instructions"].should eq("Remember the project.")
      ChatCompactSpec.compactions(requests).size.should eq(1)
    end
  end

  it "uses the latest instructions and last compacted context across multiple rounds" do
    second_output = %([{"type": "compaction", "id": "cmp_2", "encrypted_content": "second context"}])
    ChatCompactSpec.with_chat([ChatCompactSpec.body, ChatCompactSpec.body(second_output)]) do |chat, requests|
      chat.with_instructions("Old instructions").ask_later("First request")
      chat.compact
      chat.with_instructions("Answer briefly.").ask_later("Second request")

      chat.compact
      chat.ask_later("Third request")

      second = JSON.parse(ChatCompactSpec.compactions(requests)[1].body)
      second["input"].should eq(ChatCompactSpec.json(
        %([{"type": "compaction", "id": "cmp_1", "encrypted_content": "opaque context"},
           {"role": "user", "content": "Second request"}])))
      chat.render["input"].should eq(ChatCompactSpec.json(
        %([{"type": "compaction", "id": "cmp_2", "encrypted_content": "second context"},
           {"role": "user", "content": "Third request"}])))
      chat.render["instructions"].should eq("Answer briefly.")
      chat.messages.size.should eq(6)
    end
  end

  it "keeps current system attachments and cache boundaries in the rendered input" do
    ChatCompactSpec.with_chat do |chat|
      chat.with_instructions("Current instructions", cache_until_here: true).ask_later("Summarize this")
      chat.compact

      chat.render["input"].as_a.first["role"].should eq("system")
      chat.render["input"].as_a.first["content"][0]["text"].should eq("Current instructions")
      chat.render["input"].as_a.last.should eq(ChatCompactSpec.json(ChatCompactSpec::OUTPUT).as_a.last)
    end
  end

  it "forwards request hooks and headers without generation-only options" do
    ChatCompactSpec.with_chat do |chat, requests|
      chat.with_headers({"X-Trace" => "trace"}).with_temperature(0.3).ask_later("Hello")
      chat.before_request { |payload| payload["instructions"] = JSON::Any.new("Keep the names.") }

      chat.compact

      compactions = ChatCompactSpec.compactions(requests)
      compactions.size.should eq(1)
      compactions.first.headers["X-Trace"].should eq("trace")
      payload = JSON.parse(compactions.first.body)
      payload["instructions"].should eq("Keep the names.")
      payload.as_h.has_key?("temperature").should be_false
      payload.as_h.has_key?("tools").should be_false
    end
  end

  it "leaves history unchanged after cancellation during the request while retaining billed usage" do
    chats = [] of CrystalLLM::Chat
    handler = ->(context : HTTP::Server::Context, _count : Int32) do
      chats.each(&.cancel)
      context.response.content_type = "application/json"
      context.response.print(ChatCompactSpec.body)
    end
    TransportSpec.with_server(handler) do |base|
      current = ChatCompactSpec.chat(base)
      chats << current
      current.ask_later("Hello")

      expect_raises(CrystalLLM::CancelledError) { current.compact }
      current.messages.size.should eq(1)
      current.tokens.input.should eq(23)
    end
  end

  it "refuses pending local or remote tool calls before contacting the provider" do
    ChatCompactSpec.with_chat do |chat, requests|
      [false, true].each do |remote|
        call = CrystalLLM::ToolCall.new(id: "call_1", name: "search", arguments: {} of String => JSON::Any,
          remote: remote)
        chat.messages = [CrystalLLM::Message.new(role: :assistant, content: "", tool_calls: [call])]

        expect_raises(CrystalLLM::PendingToolCallsError) { chat.compact }
      end
      requests.should be_empty
    end
  end

  it "summarizes on its own side for Responses dialects without the endpoint" do
    CrystalLLM::Provider.register(:deepseek, CrystalLLM::Providers::DeepSeek)
    context = CrystalLLM.context { |config| config.deepseek_api_key = "test" }
    chat = context.chat(model: "deepseek-v4-flash", provider: :deepseek, protocol: :responses)

    chat.add_message(role: :user, content: "Hello")

    chat.compact.should be_nil
  end

  it "rejects malformed compaction responses without adding a message" do
    ChatCompactSpec.with_chat([%({"object": "response", "output": []})]) do |chat|
      expect_raises(CrystalLLM::Error, /invalid compaction response/) { chat.compact }
      chat.messages.should be_empty
    end
  end
end
