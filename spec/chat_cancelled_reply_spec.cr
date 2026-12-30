# ported from spec/ruby_llm/chat_cancelled_reply_spec.rb @ ruby_llm 2.3.0.
# ruby_llm stubs `provider.complete` (and `tool_approval_response`); these
# examples script the provider, whose fake protocol answers approvals.

require "./spec_helper"
require "./support/chat_helpers"

module ChatCancelledReplySpec
  # The chat model ruby_llm's specs test each provider with.
  MODELS = {
    "openai"    => "gpt-5.6-luna",
    "anthropic" => "claude-haiku-4-5",
    "gemini"    => "gemini-2.5-flash",
    "bedrock"   => "amazon.nova-2-lite-v1:0",
  }

  def self.configure_providers : Nil
    CrystalLLM::Provider.register(:openai, CrystalLLM::Providers::OpenAI)
    CrystalLLM::Provider.register(:anthropic, CrystalLLM::Providers::Anthropic)
    CrystalLLM::Provider.register(:gemini, CrystalLLM::Providers::Gemini)
    CrystalLLM::Provider.register(:bedrock, CrystalLLM::Providers::Bedrock)
    config = CrystalLLM.config
    config.openai_api_key = "test-key"
    config.anthropic_api_key = "test-key"
    config.gemini_api_key = "test-key"
    config.bedrock_api_key = "test-key"
    config.bedrock_secret_key = "test-secret"
    config.bedrock_region = "us-east-1"
  end

  class_property current : CrystalLLM::Chat? = nil

  class Stop < CrystalLLM::Tool
    description "Stops the chat"

    def self.tool_name : String
      "stop"
    end

    def execute
      ChatCancelledReplySpec.current.try(&.cancel)
      "stopped"
    end
  end

  def self.chunk(content : String? = nil, *, thinking : CrystalLLM::Thinking? = nil,
                 tool_calls = nil) : CrystalLLM::Chunk
    CrystalLLM::Chunk.new(role: :assistant, content: content, thinking: thinking, tool_calls: tool_calls)
  end

  # Streams *chunks*, cancels the chat, and streams one more.
  def self.stream_then_cancel(*chunks : CrystalLLM::Chunk) : Proc(ChatSpec::Call, CrystalLLM::Message)
    parts = chunks.to_a
    Proc(ChatSpec::Call, CrystalLLM::Message).new do |call|
      handler = call.on_chunk.not_nil!
      parts.each { |part| handler.call(part) }
      current.not_nil!.cancel
      handler.call(chunk(" never shown"))
      raise "The stream went on past the cancellation"
    end
  end

  def self.chat(*replies : ChatSpec::Reply) : CrystalLLM::Chat
    ChatSpec.script(replies.to_a)
    chat = ChatSpec.scripted_chat
    self.current = chat
    chat
  end

  def self.round : CrystalLLM::Message
    calls = %w[call_1 call_2].map { |id| CrystalLLM::ToolCall.new(id: id, name: "stop") }
    CrystalLLM::Message.new(role: :assistant, content: "", tool_calls: calls)
  end

  # A chat whose tool round was stopped: both of its calls cancel the chat.
  def self.stopped_chat(later : CrystalLLM::Message? = nil) : {CrystalLLM::Chat, Array(ChatSpec::Call)}
    replies = [round.as(ChatSpec::Reply)]
    replies << later if later
    calls = ChatSpec.script(replies)
    chat = ChatSpec.scripted_chat.with_tools(Stop)
    self.current = chat
    begin
      chat.ask("Go")
    rescue CrystalLLM::CancelledError
    end
    {chat, calls}
  end
end

describe CrystalLLM::Chat do
  it "keeps the text streamed so far as a cancelled assistant message" do
    chat = ChatCancelledReplySpec.chat(ChatCancelledReplySpec.stream_then_cancel(ChatCancelledReplySpec.chunk("Hel"),
      ChatCancelledReplySpec.chunk("lo")))

    expect_raises(CrystalLLM::CancelledError) { chat.ask("Hi") { |_chunk| nil } }

    reply = chat.messages.last
    reply.role.should eq("assistant")
    reply.content.should eq("Hello")
    reply.cancelled?.should be_true
    reply.finish_reason.should eq("cancelled")
  end

  it "records one cancelled usage event when the chat is cancelled as its reply streams" do
    ChatSpec.with_server(FakeLLM.chunks("Hel", "lo")) do |requests|
      recorder = CaptureInstrumenter.new
      CrystalLLM.config.instrumenter = recorder
      chat = ChatSpec.chat

      expect_raises(CrystalLLM::CancelledError) { chat.ask("Hi") { |_chunk| chat.cancel } }

      usages = recorder.events.select(&.[0].==("usage.crystal_llm")).map(&.[1])
      usages.map(&.["status"]).should eq(["cancelled"])
      chat.usage_entries.map(&.status).should eq(["cancelled"])
      requests.size.should eq(1)
    end
  end

  it "announces the partial reply to after_message" do
    chat = ChatCancelledReplySpec.chat(ChatCancelledReplySpec.stream_then_cancel(ChatCancelledReplySpec.chunk("Hello")))
    replies = [] of CrystalLLM::Message
    chat.after_message { |message| replies << message }

    expect_raises(CrystalLLM::CancelledError) { chat.ask("Hi") { |_chunk| nil } }

    replies.map(&.content).should eq(["Hello"])
  end

  it "leaves out partial thinking and unfinished tool calls" do
    call = CrystalLLM::ToolCall.new(id: "call_1", name: "lookup")
    chat = ChatCancelledReplySpec.chat(ChatCancelledReplySpec.stream_then_cancel(
      ChatCancelledReplySpec.chunk(thinking: CrystalLLM::Thinking.build(text: "Let me", signature: "sig")),
      ChatCancelledReplySpec.chunk("Looking"), ChatCancelledReplySpec.chunk(tool_calls: {"call_1" => call})))

    expect_raises(CrystalLLM::CancelledError) { chat.ask("Hi") { |_chunk| nil } }

    reply = chat.messages.last
    reply.content.should eq("Looking")
    reply.thinking.should be_nil
    reply.tool_calls.should be_empty
  end

  it "adds nothing when nothing but whitespace streamed" do
    chat = ChatCancelledReplySpec.chat(ChatCancelledReplySpec.stream_then_cancel(ChatCancelledReplySpec.chunk("\n ")))

    expect_raises(CrystalLLM::CancelledError) { chat.ask("Hi") { |_chunk| nil } }

    chat.messages.map(&.role).should eq(["user"])
  end

  it "sends the partial reply with the next question, and is complete until then" do
    sure = CrystalLLM::Message.new(role: :assistant, content: "Sure", input_tokens: 1, output_tokens: 1)
    chat = ChatCancelledReplySpec.chat(ChatCancelledReplySpec.stream_then_cancel(ChatCancelledReplySpec.chunk("Hello")),
      sure)
    calls = ChatSpec::Scripted.calls
    expect_raises(CrystalLLM::CancelledError) { chat.ask("Hi") { |_chunk| nil } }
    chat.complete?.should be_true

    chat.ask("Go on")

    calls.last.transcript.should eq([{"user", "Hi"}, {"assistant", "Hello"}, {"user", "Go on"}])
  end

  ChatCancelledReplySpec::MODELS.each do |slug, model|
    it "sends the partial reply to #{slug} as an ordinary assistant turn" do
      ChatCancelledReplySpec.configure_providers
      payload = ->(finish_reason : String) do
        provider_chat = CrystalLLM::Chat.new(model: model, provider: slug)
        provider_chat.add_message(role: :user, content: "Hi")
        provider_chat.add_message(role: :assistant, content: "Hel", finish_reason: finish_reason)
        provider_chat.add_message(role: :user, content: "Go on")
        provider_chat.render
      end

      payload.call("cancelled").should eq(payload.call("stop"))
    end
  end

  context "when a tool round was stopped" do
    it "marks the closed call and stays stopped" do
      chat, calls = ChatCancelledReplySpec.stopped_chat

      chat.messages.last.cancelled?.should be_true
      chat.complete?.should be_true

      chat.complete

      calls.size.should eq(1)
    end

    it "marks the refusal that closes a remote call" do
      remote = CrystalLLM::ToolCall.new(id: "call_r", name: "search", remote: true)
      local = CrystalLLM::ToolCall.new(id: "call_l", name: "stop")
      chat, _calls = ChatCancelledReplySpec.stopped_chat(
        CrystalLLM::Message.new(role: :assistant, content: "", tool_calls: [local, remote]))

      expect_raises(CrystalLLM::CancelledError) { chat.ask("Go on") }

      chat.messages.last.cancelled?.should be_true
      chat.complete?.should be_true
    end

    it "goes on with the next question" do
      chat, _calls = ChatCancelledReplySpec.stopped_chat(CrystalLLM::Message.new(role: :assistant, content: "Hi"))

      chat.ask("Again").content.should eq("Hi")
    end
  end
end
