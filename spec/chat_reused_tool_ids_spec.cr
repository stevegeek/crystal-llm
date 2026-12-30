# ported from spec/ruby_llm/chat_reused_tool_ids_spec.rb @ ruby_llm 2.3.0.
# ruby_llm stubs `complete` on the OpenAI provider of the chat; here an
# OpenAI provider whose `complete` answers from a script stands in for it,
# so rendering, approvals, and replay still go through the OpenAI protocols.

require "./spec_helper"
require "./support/chat_helpers"

module ChatReusedToolIdsSpec
  OPENAI = "gpt-5.6-luna"

  alias Reply = CrystalLLM::Message | Proc(Array(CrystalLLM::Message), CrystalLLM::Protocol::ChunkHandler?, CrystalLLM::Message)

  class_getter executions = [] of String

  # OpenAI, with `complete` answered from `replies`.
  class ScriptedOpenAI < CrystalLLM::Providers::OpenAI
    protocol :responses, CrystalLLM::Providers::OpenAI::Responses
    protocol :chat_completions, CrystalLLM::Protocols::ChatCompletions

    class_property replies = [] of Reply
    class_property requests = 0

    def complete(messages : Array(CrystalLLM::Message), *, tools : Hash(String, CrystalLLM::Tool),
                 temperature : Float64?, model : CrystalLLM::Model,
                 provider_options : CrystalLLM::Protocol::Payload = CrystalLLM::Protocol::Payload.new,
                 headers : CrystalLLM::Protocol::Headers = CrystalLLM::Protocol::Headers.new,
                 schema : CrystalLLM::Protocol::Payload? = nil, max_output_tokens : Int? = nil,
                 thinking : CrystalLLM::Thinking::Config? = nil, citations : Bool = false,
                 caching : CrystalLLM::Protocol::Caching = nil, tool_prefs : CrystalLLM::Protocol::Payload? = nil,
                 protocol : String | Symbol | Nil = nil,
                 before_request : Array(CrystalLLM::Protocol::BeforeRequest) = [] of CrystalLLM::Protocol::BeforeRequest,
                 usage_recorder : CrystalLLM::Protocol::UsageRecorder? = nil,
                 progress_recorder : CrystalLLM::Protocol::ProgressRecorder? = nil,
                 provider_tools : Array(CrystalLLM::Tools::ProviderTools::Entry) = [] of CrystalLLM::Tools::ProviderTools::Entry,
                 compaction : CrystalLLM::Protocol::Payload? = nil, end_user : String? = nil,
                 on_chunk : CrystalLLM::Protocol::ChunkHandler? = nil) : CrystalLLM::Message
      @@requests += 1
      reply = @@replies.shift? || raise "The scripted OpenAI provider has no reply left"
      case reply
      in CrystalLLM::Message then reply
      in Proc                then reply.call(messages, on_chunk)
      end
    end
  end

  class Lookup < CrystalLLM::Tool
    def name : String
      "lookup"
    end

    def execute(city : String)
      ChatReusedToolIdsSpec.executions << city
      "Weather in #{city}"
    end
  end

  class ApprovedLookup < Lookup
    requires_approval
  end

  def self.chat(tool = Lookup) : CrystalLLM::Chat
    CrystalLLM::Provider.register(:openai, ScriptedOpenAI)
    CrystalLLM.config.openai_api_key = "test-key"
    ScriptedOpenAI.replies = [] of Reply
    ScriptedOpenAI.requests = 0
    CrystalLLM.chat(model: OPENAI, provider: :openai).with_tools(tool)
  end

  def self.response(city : String) : CrystalLLM::Message
    call = CrystalLLM::ToolCall.new(provider_call_id: "call_1", name: "lookup",
      arguments: {"city" => JSON::Any.new(city)})
    CrystalLLM::Message.new(role: :assistant, content: "", tool_calls: {call.provider_call_id => call})
  end

  def self.answer_with(*responses : CrystalLLM::Message) : Nil
    replies = responses.to_a.map(&.as(Reply))
    replies << CrystalLLM::Message.new(role: :assistant, content: "Done")
    ScriptedOpenAI.replies = replies
  end

  def self.invocation_ids(chat : CrystalLLM::Chat) : Array(String?)
    chat.messages.select(&.tool_call?).flat_map { |message| message.tool_calls.keys.map(&.as(String?)) }
  end

  def self.input_items(chat : CrystalLLM::Chat, type : String) : Array(JSON::Any)
    chat.render["input"].as_a.select { |item| item["type"]? == type }
  end
end

describe CrystalLLM::Chat do
  before_each { ChatReusedToolIdsSpec.executions.clear }

  it "executes each new invocation and pairs it with its own result" do
    chat = ChatReusedToolIdsSpec.chat
    ChatReusedToolIdsSpec.answer_with(ChatReusedToolIdsSpec.response("Paris"), ChatReusedToolIdsSpec.response("London"))

    chat.ask("Check both cities").content.should eq("Done")
    ChatReusedToolIdsSpec.executions.should eq(%w[Paris London])
    first, second = chat.messages.select(&.tool_call?)
    first.tool_results.map(&.content).should eq(["Weather in Paris"])
    second.tool_results.map(&.content).should eq(["Weather in London"])
    ChatReusedToolIdsSpec::ScriptedOpenAI.requests.should eq(3)
  end

  it "distinguishes repeated IDs in messages appended by the application" do
    chat = ChatReusedToolIdsSpec.chat
    chat.add_message(ChatReusedToolIdsSpec.response("Paris"))
    chat.run_tools
    chat.add_message(ChatReusedToolIdsSpec.response("London"))
    chat.run_tools

    ChatReusedToolIdsSpec.executions.should eq(%w[Paris London])
  end

  it "pairs an appended result with the latest call that reused its provider ID" do
    chat = ChatReusedToolIdsSpec.chat
    chat.with_model(ChatReusedToolIdsSpec::OPENAI, provider: :openai, protocol: :responses)
    %w[Paris London].each do |city|
      chat.add_message(ChatReusedToolIdsSpec.response(city))
      chat.add_message(role: :tool, content: "Weather in #{city}", tool_call_id: "call_1")
    end
    chat.add_message(role: :assistant, content: "Done")

    first, second = chat.messages.select(&.tool_call?)
    first.tool_results.map(&.content).should eq(["Weather in Paris"])
    second.tool_results.map(&.content).should eq(["Weather in London"])
    results = ChatReusedToolIdsSpec.input_items(chat, "function_call_output")
    results.map(&.["call_id"]).should eq(%w[call_1 call_1])
    results.map(&.["output"]).should eq(["Weather in Paris", "Weather in London"])
  end

  it "does not carry a one-time approval to a new invocation with identical arguments" do
    chat = ChatReusedToolIdsSpec.chat(ChatReusedToolIdsSpec::ApprovedLookup)
    ChatReusedToolIdsSpec.answer_with(ChatReusedToolIdsSpec.response("Paris"), ChatReusedToolIdsSpec.response("Paris"))
    chat.ask("Check twice")
    first = chat.pending_questions.find!(&.approval?).tool_call.not_nil!
    chat.approve(first)
    chat.complete

    ChatReusedToolIdsSpec.executions.should eq(["Paris"])
    (chat.waiting? && chat.pending_questions.any?(&.approval?)).should be_true
    second = chat.pending_questions.find!(&.approval?).tool_call.not_nil!
    second.id.should_not eq(first.id)

    chat.approve(first.id.not_nil!)
    chat.complete
    ChatReusedToolIdsSpec.executions.should eq(["Paris"])

    chat.approve(second)
    chat.complete.try(&.content).should eq("Done")
    ChatReusedToolIdsSpec.executions.should eq(%w[Paris Paris])
  end

  it "preserves identities when a partially answered conversation is restored" do
    chat = ChatReusedToolIdsSpec.chat
    ChatReusedToolIdsSpec.answer_with(ChatReusedToolIdsSpec.response("Paris"), ChatReusedToolIdsSpec.response("London"))
    chat.ask_later("Check both cities")
    chat.generate
    chat.run_tools
    chat.generate
    ids = ChatReusedToolIdsSpec.invocation_ids(chat)

    restored = CrystalLLM.chat(model: ChatReusedToolIdsSpec::OPENAI, provider: :openai)
      .with_tools(ChatReusedToolIdsSpec::Lookup)
    restored.messages = chat.messages.map(&.to_h)
    restored.run_tools.run_tools

    ChatReusedToolIdsSpec.executions.should eq(%w[Paris London])
    ChatReusedToolIdsSpec.invocation_ids(restored).should eq(ids)
  end

  it "replays the provider IDs while keeping the invocations distinct locally" do
    chat = ChatReusedToolIdsSpec.chat
    chat.with_model(ChatReusedToolIdsSpec::OPENAI, provider: :openai, protocol: :responses)
    ChatReusedToolIdsSpec.answer_with(ChatReusedToolIdsSpec.response("Paris"), ChatReusedToolIdsSpec.response("London"))
    chat.ask("Check both cities")

    calls = ChatReusedToolIdsSpec.input_items(chat, "function_call")
    results = ChatReusedToolIdsSpec.input_items(chat, "function_call_output")

    calls.map(&.["call_id"]).should eq(%w[call_1 call_1])
    results.map(&.["call_id"]).should eq(%w[call_1 call_1])
    results.map(&.["output"]).should eq(["Weather in Paris", "Weather in London"])
    ChatReusedToolIdsSpec.invocation_ids(chat).uniq.size.should eq(2)
  end

  it "uses the same invocation ID in streamed chunks, callbacks and results" do
    chat = ChatReusedToolIdsSpec.chat
    chunks = [] of String?
    callbacks = [] of String?
    cities = %w[Paris London]
    streamed = Proc(Array(CrystalLLM::Message), CrystalLLM::Protocol::ChunkHandler?, CrystalLLM::Message).new do |_messages, on_chunk|
      handler = on_chunk.not_nil!
      if city = cities.shift?
        accumulator = CrystalLLM::Protocol::StreamAccumulator.new
        call = ChatReusedToolIdsSpec.response(city).tool_calls.values.first
        chunk = CrystalLLM::Chunk.new(role: :assistant, content: "", tool_calls: {0 => call})
        accumulator.add(chunk)
        handler.call(chunk)
        accumulator.to_message(nil)
      else
        handler.call(CrystalLLM::Chunk.new(role: :assistant, content: "Done"))
        CrystalLLM::Message.new(role: :assistant, content: "Done")
      end
    end
    ChatReusedToolIdsSpec::ScriptedOpenAI.replies = Array.new(3) { streamed.as(ChatReusedToolIdsSpec::Reply) }
    chat.before_tool_call { |call| callbacks << call.id }

    chat.ask("Check both cities") { |chunk| chunks.concat(chunk.tool_calls.values.map(&.id)) if chunk.tool_call? }

    ChatReusedToolIdsSpec.executions.should eq(%w[Paris London])
    chunks.size.should eq(2)
    chunks.uniq.size.should eq(2)
    callbacks.should eq(chunks)
    chat.messages.select(&.tool_result?).map(&.tool_call_id).should eq(chunks)
  end

  it "does not change an earlier invocation when a provider returns the same message object again" do
    chat = ChatReusedToolIdsSpec.chat
    repeated = ChatReusedToolIdsSpec.response("Paris")
    ChatReusedToolIdsSpec.answer_with(repeated, repeated)
    chat.ask("Check twice")

    first, second = chat.messages.select(&.tool_call?)
    ChatReusedToolIdsSpec.executions.should eq(%w[Paris Paris])
    first.tool_results.size.should eq(1)
    second.tool_results.size.should eq(1)
    first.tool_calls.keys.should_not eq(second.tool_calls.keys)
    repeated.tool_calls.keys.should eq(["call_1"])
  end

  it "pairs a manually supplied result with the provider call" do
    chat = ChatReusedToolIdsSpec.chat
    chat.with_model(ChatReusedToolIdsSpec::OPENAI, provider: :openai, protocol: :responses)
    ChatReusedToolIdsSpec.answer_with(ChatReusedToolIdsSpec.response("Paris"))
    chat.ask_later("Check Paris")
    call = chat.generate.tool_calls.values.first
    chat.add_message(role: :tool, content: "Sunny", tool_call_id: call.id)

    last = chat.render["input"].as_a.last
    last["type"].should eq("function_call_output")
    last["call_id"].should eq("call_1")
    last["output"].should eq("Sunny")
  end

  it "keeps remote approvals separate while replaying their original IDs and content" do
    chat = ChatReusedToolIdsSpec.chat
    chat.with_model(ChatReusedToolIdsSpec::OPENAI, provider: :openai, protocol: :responses)
    raw = JSON.parse(%([{"type": "mcp_approval_request", "id": "approval_1", "name": "lookup", "arguments": "{}"}]))
    responses = Array.new(2) do
      call = CrystalLLM::ToolCall.new(id: "approval_1", name: "lookup", remote: true)
      CrystalLLM::Message.new(role: :assistant, content: "", tool_calls: {call.id => call}, raw_content: raw)
    end
    ChatReusedToolIdsSpec.answer_with(responses[0], responses[1])
    chat.ask("Look up both")
    chat.approve(chat.pending_questions.find!(&.approval?)).complete

    (chat.waiting? && chat.pending_questions.any?(&.approval?)).should be_true
    chat.decline(chat.pending_questions.find!(&.approval?))
    chat.complete

    ChatReusedToolIdsSpec.executions.should be_empty
    chat.messages.select(&.tool_call?).map(&.raw_content).should eq([raw, raw])
    ChatReusedToolIdsSpec.input_items(chat, "mcp_approval_response").should eq([
      JSON.parse(%({"type": "mcp_approval_response", "approval_request_id": "approval_1", "approve": true})),
      JSON.parse(%({"type": "mcp_approval_response", "approval_request_id": "approval_1", "approve": false})),
    ])
  end
end
