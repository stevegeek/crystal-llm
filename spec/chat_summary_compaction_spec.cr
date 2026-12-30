# ported from spec/ruby_llm/chat_summary_compaction_spec.rb @ ruby_llm 2.3.0
# OpenAI and Anthropic answer from a local server, with no retries. Where
# ruby_llm stubs a private method of the chat, these examples override it in
# a subclass (`Tapped`), and a small context window comes from the registry.

require "./spec_helper"
require "./support/chat_helpers"
require "./support/openai_provider"

module ChatSummaryCompactionSpec
  alias Reply = FakeLLM::Reply | Proc(FakeLLM::Reply)
  alias Compaction = CrystalLLM::Chat::Compaction

  OPENAI    = "gpt-5.6-luna"
  SECOND    = "gpt-4.1-mini"
  THIRD     = "gpt-5.4-nano"
  ANTHROPIC = "claude-haiku-4-5"
  LEFT_OUT  = CrystalLLM::Chat::ContextBudget::LEFT_OUT

  class Account
    include CrystalLLM::Accounting::Usage::Owner
  end

  ACCOUNT = Account.new

  # A chat whose way to a summary the examples can change.
  class Tapped < CrystalLLM::Chat
    # Runs in place of asking for a summary in place, which then writes none.
    property instead_of_in_place : Proc(Nil)?
    # Run before each request for a summary.
    property before_in_place_request : Proc(Nil)?
    property before_summary_request : Proc(Nil)?
    property before_writing : Proc(Nil)?
    getter in_place_count = 0
    getter written_count = 0

    def own?(model : CrystalLLM::Model, provider : CrystalLLM::Provider) : Bool
      own_model?(model, provider)
    end

    private def summarized_in_place(compaction : CrystalLLM::Chat::Compaction,
                                    plan : CrystalLLM::Chat::Compaction::Plan,
                                    queue : Array(CrystalLLM::Fallback)) : CrystalLLM::Message?
      @in_place_count += 1
      if instead = @instead_of_in_place
        instead.call
        return
      end
      super
    end

    private def in_place_completion(compaction : CrystalLLM::Chat::Compaction,
                                    plan : CrystalLLM::Chat::Compaction::Plan) : CrystalLLM::Message
      @before_in_place_request.try(&.call)
      super
    end

    private def summary_completion(compaction : CrystalLLM::Chat::Compaction,
                                   plan : CrystalLLM::Chat::Compaction::Plan, *, model : CrystalLLM::Model,
                                   provider : CrystalLLM::Provider, protocol : String?) : CrystalLLM::Message
      @before_summary_request.try(&.call)
      super
    end

    private def write_summary(compaction : CrystalLLM::Chat::Compaction,
                              plan : CrystalLLM::Chat::Compaction::Plan,
                              writer : CrystalLLM::Chat::SummaryWriter, *,
                              in_place : Bool, queue : Array(CrystalLLM::Fallback)) : CrystalLLM::Message
      @written_count += 1
      @before_writing.try(&.call)
      super
    end
  end

  # A file store that cannot take an attachment.
  class FailingStore < CrystalLLM::FileStore::Memory
    def initialize(@error : Exception)
      super()
    end

    def store_attachment(attachment : CrystalLLM::Attachment, & : CrystalLLM::StoredFile ->) : CrystalLLM::StoredFile
      raise @error
    end
  end

  class Lookup < CrystalLLM::Tool
    description "Looks something up"

    def self.tool_name : String
      "lookup"
    end

    def execute
      "never run"
    end
  end

  class LongLookup < CrystalLLM::Tool
    description "Looks something up"

    def self.tool_name : String
      "lookup"
    end

    def execute
      "x" * 15_000
    end
  end

  # The local server: what each provider answers, and what it was asked.
  class Server
    getter requests = [] of JSON::Any
    getter anthropic = [] of TransportSpec::Request
    getter openai = [] of TransportSpec::Request
    property replies = [] of Reply
    property anthropic_replies = [] of Reply

    def answer(context : HTTP::Server::Context, request : TransportSpec::Request) : Nil
      if request.resource.starts_with?("/v1/messages")
        @anthropic << request
        reply = @anthropic_replies.size > 1 ? @anthropic_replies.shift : @anthropic_replies.first
      else
        @openai << request
        @requests << JSON.parse(request.body)
        reply = @replies.size > 1 ? @replies.shift : @replies.first
      end
      reply = reply.call if reply.is_a?(Proc)
      context.response.status_code = reply.status
      context.response.content_type = reply.content_type
      context.response.print(reply.body)
    end
  end

  def self.with_server(*replies : Reply, anthropic : Array(FakeLLM::Reply) = [] of FakeLLM::Reply,
                       & : Server ->) : Nil
    server = Server.new
    server.replies = replies.to_a.map(&.as(Reply))
    server.anthropic_replies = anthropic.map(&.as(Reply))
    seen = [] of TransportSpec::Request
    handler = ->(context : HTTP::Server::Context, count : Int32) { server.answer(context, seen[count - 1]) }
    TransportSpec.with_server(handler) do |base, requests|
      seen = requests
      CrystalLLM::Provider.register(:openai, CrystalLLM::Providers::OpenAI)
      CrystalLLM::Provider.register(:anthropic, CrystalLLM::Providers::Anthropic)
      config = CrystalLLM.config
      config.openai_api_key = "test"
      config.openai_api_base = "#{base}/v1"
      config.anthropic_api_key = "test"
      config.anthropic_api_base = base
      config.max_retries = 0
      yield server
    end
  end

  def self.usage(input : Int32, output : Int32)
    {prompt_tokens: input, completion_tokens: output}
  end

  def self.completion(content : String, *, input : Int32 = 10, output : Int32 = 5) : FakeLLM::Reply
    FakeLLM.json({id: "chatcmpl-1", object: "chat.completion", model: OPENAI,
                  choices: [{index: 0, message: {role: "assistant", content: content}, finish_reason: "stop"}],
                  usage: usage(input, output)})
  end

  # Summaries stream, so their replies go back as events.
  def self.summary_reply(content : String, *, input : Int32 = 10, output : Int32 = 5,
                         finish_reason : String = "stop") : FakeLLM::Reply
    streamed({role: "assistant", content: content}, input, output, finish_reason)
  end

  def self.streamed(delta, input : Int32, output : Int32, finish_reason : String) : FakeLLM::Reply
    base = {id: "chatcmpl-1", object: "chat.completion.chunk", model: OPENAI}
    FakeLLM.stream(
      base.merge({choices: [{index: 0, delta: delta, finish_reason: nil}]}),
      base.merge({choices: [{index: 0, delta: {} of String => String, finish_reason: finish_reason}]}),
      base.merge({choices: [] of String, usage: usage(input, output)}))
  end

  def self.tool_call_reply : FakeLLM::Reply
    calls = [{index: 0, id: "call_9", type: "function", function: {name: "lookup", arguments: "{}"}}]
    streamed({role: "assistant", content: "", tool_calls: calls}, 10, 5, "tool_calls")
  end

  def self.failure(status : Int32, message : String, code : String? = nil) : FakeLLM::Reply
    FakeLLM.json({error: {message: message, type: "error", code: code}}, status: status)
  end

  def self.too_long(limit : Int32 = 128_000) : FakeLLM::Reply
    failure(400, "This model's maximum context length is #{limit} tokens.", "context_length_exceeded")
  end

  def self.unavailable : FakeLLM::Reply
    failure(503, "Service unavailable")
  end

  def self.overloaded : FakeLLM::Reply
    FakeLLM::Reply.new(status: 529, body: "{}")
  end

  def self.anthropic_summary : FakeLLM::Reply
    events = [
      {type: "message_start", message: {id: "msg_1", type: "message", role: "assistant", content: [] of String,
                                        model: ANTHROPIC, usage: {input_tokens: 300, output_tokens: 1}}},
      {type: "content_block_start", index: 0, content_block: {type: "text", text: ""}},
      {type: "content_block_delta", index: 0, delta: {type: "text_delta", text: "The summary."}},
      {type: "content_block_stop", index: 0},
      {type: "message_delta", delta: {stop_reason: "end_turn"}, usage: {output_tokens: 40}},
      {type: "message_stop"},
    ].map(&.to_json)
    body = events.join { |event| "event: #{JSON.parse(event)["type"]}\ndata: #{event}\n\n" }
    FakeLLM::Reply.new(body: body, content_type: "text/event-stream")
  end

  def self.anthropic_answer(content : String, input : Int32) : FakeLLM::Reply
    FakeLLM.json({id: "msg_0", type: "message", role: "assistant", model: ANTHROPIC,
                  content: [{type: "text", text: content}], stop_reason: "end_turn",
                  usage: {input_tokens: input, output_tokens: 5}})
  end

  def self.plain_chat(model : String = OPENAI) : Tapped
    Tapped.new(model: model, provider: :openai, protocol: :chat_completions)
  end

  def self.chat_with(at : Int32 = 1_000, model : String = OPENAI, **options) : Tapped
    plain_chat(model).with_compaction(**options, at: at)
  end

  # The summary from a transcript, as for a summary model of its own,
  # without a second provider to answer.
  def self.from_transcript(chat : Tapped) : Tapped
    chat.instead_of_in_place = -> { }
    chat
  end

  def self.turns(chat : Tapped, count : Int32, input : Int32 = 100) : Tapped
    count.times do |turn|
      chat.add_message(role: :user, content: "Question #{turn}")
      chat.add_message(role: :assistant, content: "Answer #{turn} #{"detail " * 20}", input_tokens: input)
    end
    chat
  end

  def self.chat_with_image : Tapped
    chat = from_transcript(chat_with(at: 100_000))
    chat.add_message(role: :user, content: "Question 0", attachments: [File.expand_path("fixtures/ruby.png", __DIR__)])
    chat.add_message(role: :assistant, content: "Answer 0")
    turns(chat, 1)
  end

  def self.summaries(chat : CrystalLLM::Chat) : Array(CrystalLLM::Message)
    chat.messages.select(&.compaction?)
  end

  def self.summary_texts(chat : CrystalLLM::Chat) : Array(String?)
    summaries(chat).map(&.content)
  end

  def self.contents(messages : Array(CrystalLLM::Message)) : Array(String?)
    messages.map(&.content)
  end

  def self.sent(request : JSON::Any) : Array({String, String})
    request["messages"].as_a.map { |message| {message["role"].as_s, message["content"].as_s} }
  end

  def self.first_text(request : JSON::Any) : String
    request["messages"].as_a.first["content"].as_s
  end

  def self.last_text(request : JSON::Any) : String
    request["messages"].as_a.last["content"].as_s
  end

  def self.output_caps(request : JSON::Any) : Array(Int64)
    [request["max_tokens"]?, request["max_completion_tokens"]?].compact.map(&.as_i64)
  end

  def self.add_call(chat : CrystalLLM::Chat, id : String, input_tokens : Int32? = nil) : Nil
    chat.add_message(CrystalLLM::Message.new(role: :assistant, content: "", input_tokens: input_tokens,
      tool_calls: [CrystalLLM::ToolCall.new(id: id, name: "lookup")]))
  end

  def self.spend(chat : CrystalLLM::Chat, total : Number) : Nil
    tokens = CrystalLLM::Tokens.new(input: 1)
    chat.usage_entries << CrystalLLM::Accounting::Usage::Entry.new(operation: :chat, provider: "openai",
      model: chat.model.id, status: :succeeded, tokens: tokens,
      cost: CrystalLLM::Cost.from_h({total: total}, tokens: tokens))
  end

  def self.stands_in(summary : String = "The summary.") : String
    "#{Compaction::STANDS_IN}\n#{summary}"
  end

  # Records what each fallback callback saw.
  def self.watch_fallbacks(chat : Tapped, seen : Array({Symbol, String, String?})) : Tapped
    chat.before_fallback { |fallback| seen << {:before, fallback.from.not_nil!.id, fallback.to.not_nil!.id} }
    chat.after_fallback { |fallback| seen << {:after, fallback.to.not_nil!.id, fallback.fallback_error.try(&.class.name)} }
    chat
  end

  # Capture what is instrumented while the block runs.
  def self.instrumented : CaptureInstrumenter
    instrumenter = CaptureInstrumenter.new
    CrystalLLM.config.instrumenter = instrumenter
    instrumenter
  end

  def self.events(instrumenter : CaptureInstrumenter, name : String)
    instrumenter.events.select { |(event, _)| event == name }.map(&.last)
  end

  # Adds a copy of the OpenAI model with a small context window.
  def self.small_window_model : String
    models = CrystalLLM.models.all.dup
    model = CrystalLLM.models.find(OPENAI, provider: :openai)
    models << CrystalLLM::Model.new(model.to_h.merge({"id"             => JSON::Any.new("small-window"),
                                                      "context_window" => JSON::Any.new(8_192_i64)}))
    CrystalLLM.config.model_registry_store = ChatSpec::RegistryStore.new(models)
    CrystalLLM::Models.reset!
    "small-window"
  end

  def self.long_turns(chat : Tapped, count : Int32) : Tapped
    count.times do |turn|
      chat.add_message(role: :user, content: "Question #{turn}")
      chat.add_message(role: :assistant, content: "Answer #{turn} #{"x" * 40_000}", input_tokens: 100)
    end
    chat
  end

  def self.looked_up(chat : Tapped, count : Int32) : Tapped
    count.times do |turn|
      chat.add_message(role: :user, content: "Question #{turn}")
      add_call(chat, "call_#{turn}", 100)
      chat.add_message(role: :tool, content: "Result #{turn} #{"x" * 8_000}", tool_call_id: "call_#{turn}")
      chat.add_message(role: :assistant, content: "Answer #{turn}", input_tokens: 100)
    end
    chat
  end

  def self.budgeted : Tapped
    from_transcript(chat_with(at: 100_000)).with_context_budget(window: 10_000, per_request: 0.5)
  end

  # The scripted provider's side of the long turns.
  module Scripted
    def self.call_reply(id : String, input : Int32) : CrystalLLM::Message
      CrystalLLM::Message.new(role: :assistant, content: "", input_tokens: input, output_tokens: 5,
        finish_reason: "tool_calls", tool_calls: [CrystalLLM::ToolCall.new(id: id, name: "lookup")])
    end

    def self.answer_reply(content : String, input : Int32) : CrystalLLM::Message
      CrystalLLM::Message.new(role: :assistant, content: content, input_tokens: input, output_tokens: 5,
        finish_reason: "stop")
    end

    def self.chat(earlier_turns : Int32 = 0, **options) : CrystalLLM::Chat
      chat = ChatSpec.scripted_chat.with_tools(LongLookup).with_compaction(**options, at: 20_000)
      earlier_turns.times do |turn|
        chat.add_message(role: :user, content: "Question #{turn}")
        chat.add_message(role: :assistant, content: "y" * 12_000, input_tokens: 100)
      end
      chat
    end

    def self.summary?(call : ChatSpec::Call) : Bool
      call.messages.last.content.to_s.includes?("Write the summary now")
    end

    def self.results(call : ChatSpec::Call) : Array(String?)
      call.messages.select(&.tool_result?).map(&.content)
    end
  end
end

private alias SpecHelp = ChatSummaryCompactionSpec

describe CrystalLLM::Chat do
  it "summarizes after an answer that measured the threshold, keeping the latest turns" do
    SpecHelp.with_server(SpecHelp.completion("Answer 6", input: 1_200),
      SpecHelp.summary_reply("The summary.", input: 300, output: 40)) do |server|
      chat = SpecHelp.turns(SpecHelp.chat_with, 6)

      chat.ask("Question 6").content.should eq("Answer 6")

      SpecHelp.summaries(chat).size.should eq(1)
      chat.messages.last.content.should eq("The summary.")
      chat.messages.last.role.should eq("assistant")
      SpecHelp.sent(server.requests.last)[0...-1].should eq(
        SpecHelp.sent(server.requests.first) + [{"assistant", "Answer 6"}])
      asked = SpecHelp.last_text(server.requests.last)
      asked.should start_with("Write a summary of the conversation")
      asked.should contain("Summarize only the conversation before the last 1 user messages")
      asked.should contain("Do not call tools.")
      server.requests.last["stream"].should eq(true)
    end
  end

  describe "a summary written in place" do
    it "sends the chat its own tools, so the request reads the prompt cache" do
      SpecHelp.with_server(SpecHelp.completion("Answer 6", input: 1_200), SpecHelp.summary_reply("The summary.")) do |server|
        chat = SpecHelp.turns(SpecHelp.chat_with.with_tools(SpecHelp::Lookup).with_instructions("Be brief."), 6)

        chat.ask("Question 6")

        server.requests.last["tools"].should eq(server.requests.first["tools"])
        server.requests.last["messages"][0].should eq(server.requests.first["messages"][0])
        SpecHelp.summary_texts(chat).should eq(["The summary."])
      end
    end

    it "is written from a transcript instead when the model calls a tool" do
      SpecHelp.with_server(SpecHelp.completion("Answer 6", input: 1_200), SpecHelp.tool_call_reply,
        SpecHelp.summary_reply("The summary.")) do |server|
        chat = SpecHelp.turns(SpecHelp.chat_with.with_tools(SpecHelp::Lookup), 6)

        chat.ask("Question 6")

        SpecHelp.summary_texts(chat).should eq(["The summary."])
        chat.messages.select(&.tool_result?).should be_empty
        server.requests.size.should eq(3)
        server.requests.last["tools"]?.should be_nil
        SpecHelp.first_text(server.requests.last).should contain("Write a summary of the conversation")
      end
    end

    it "is written in place when the summary model named is the chat own" do
      SpecHelp.with_server(SpecHelp.completion("Answer 6", input: 1_200), SpecHelp.summary_reply("The summary.")) do |server|
        model = CrystalLLM.models.find(SpecHelp::OPENAI, provider: :openai)
        chat = SpecHelp.turns(SpecHelp.plain_chat.with_compaction(at: 1_000, model: model), 6)

        chat.ask("Question 6")

        SpecHelp.last_text(server.requests.last).should contain("Do not call tools.")
      end
    end

    it "does not count a model the chat provider does not know as the chat own" do
      SpecHelp.with_server(SpecHelp.completion("unused")) do
        chat = SpecHelp.plain_chat
        unknown = OpenAISpec.model("no-such-model")

        chat.own?(unknown, chat.provider).should be_false
      end
    end

    it "is written from a transcript when a tool choice is forced" do
      SpecHelp.with_server(SpecHelp.completion("Answer 6", input: 1_200), SpecHelp.summary_reply("The summary.")) do |server|
        chat = SpecHelp.turns(SpecHelp.chat_with.with_tools(SpecHelp::Lookup).with_tool_options(choice: :required), 6)

        chat.ask("Question 6")

        SpecHelp.summary_texts(chat).should eq(["The summary."])
        server.requests.last["tools"]?.should be_nil
      end
    end

    it "counts a model named by an alias as the chat own" do
      SpecHelp.with_server(SpecHelp.completion("unused")) do
        chat = SpecHelp::Tapped.new(model: SpecHelp::ANTHROPIC, provider: :anthropic)
        model, provider = CrystalLLM::Models.resolve(SpecHelp::ANTHROPIC)

        model.id.should_not eq(chat.model.id)
        chat.own?(model, provider).should be_true
      end
    end

    it "is written from a transcript instead when the request fails" do
      SpecHelp.with_server(SpecHelp.completion("Answer 6", input: 1_200), SpecHelp.failure(400, "Unsupported"),
        SpecHelp.summary_reply("The summary.")) do |server|
        chat = SpecHelp.turns(SpecHelp.chat_with, 6)

        chat.ask("Question 6")

        SpecHelp.summary_texts(chat).should eq(["The summary."])
        SpecHelp.first_text(server.requests.last).should contain("Write a summary of the conversation")
      end
    end
  end

  it "summarizes from a transcript when the summary has a model of its own" do
    SpecHelp.with_server(SpecHelp.completion("Answer 6", input: 1_200),
      anthropic: [SpecHelp.anthropic_summary]) do |server|
      chat = SpecHelp.turns(SpecHelp.plain_chat.with_compaction(at: 1_000, model: SpecHelp::ANTHROPIC), 6)

      chat.ask("Question 6")

      SpecHelp.summary_texts(chat).should eq(["The summary."])
      server.anthropic.size.should eq(1)
      body = JSON.parse(server.anthropic.first.body)
      body["system"].to_json.should contain("Write a summary of the conversation")
      body["tools"]?.should be_nil
      body["messages"].as_a.last["content"].to_json.should contain("Question 0")
    end
  end

  it "sends a summary model a transcript of the turns it covers, without tools" do
    SpecHelp.with_server(SpecHelp.completion("Answer 6", input: 1_200),
      SpecHelp.summary_reply("The summary.", input: 300, output: 40)) do |server|
      chat = SpecHelp.turns(SpecHelp.from_transcript(SpecHelp.chat_with), 6)

      chat.ask("Question 6")

      SpecHelp.summaries(chat).size.should eq(1)
      SpecHelp.first_text(server.requests.last).should contain("Write a summary of the conversation")
      SpecHelp.last_text(server.requests.last).should contain("Question 0")
      SpecHelp.last_text(server.requests.last).should contain("Write the summary now")
      SpecHelp.last_text(server.requests.last).should_not contain("Question 6")
      server.requests.last["tools"]?.should be_nil
    end
  end

  it "sends the summary in place of the turns it covers, after the instructions" do
    SpecHelp.with_server(SpecHelp.completion("Answer 6", input: 1_200), SpecHelp.summary_reply("The summary."),
      SpecHelp.completion("Answer 7")) do |server|
      chat = SpecHelp.turns(SpecHelp.chat_with.with_instructions("Be brief."), 6)
      chat.ask("Question 6")

      chat.ask("Question 7")

      messages = SpecHelp.sent(server.requests.last)
      messages.first(3).should eq([{"developer", "Be brief."}, {"user", SpecHelp.stands_in},
                                   {"assistant", CrystalLLM::Chat::Compaction::ACKNOWLEDGED}])
      messages.join(&.last).should_not contain("Question 0")
      messages.last.should eq({"user", "Question 7"})
      SpecHelp.contents(chat.messages).should contain("Question 0")
    end
  end

  it "keeps what it sends before the latest turn the same from one request to the next" do
    SpecHelp.with_server(SpecHelp.completion("Answer 6", input: 1_200), SpecHelp.summary_reply("The summary."),
      SpecHelp.completion("Answer 7", input: 600), SpecHelp.completion("Answer 8", input: 650)) do |server|
      chat = SpecHelp.turns(SpecHelp.chat_with, 6)
      chat.ask("Question 6")

      chat.ask("Question 7")
      chat.ask("Question 8")

      earlier, later = server.requests.last(2).map { |request| request["messages"].as_a.map(&.to_json) }
      later.first(earlier.size).should eq(earlier)
    end
  end

  it "waits until the conversation grows by a quarter of the threshold before summarizing again" do
    SpecHelp.with_server(SpecHelp.completion("Answer 6", input: 1_200), SpecHelp.summary_reply("The summary."),
      SpecHelp.completion("Answer 7", input: 1_050), SpecHelp.completion("Answer 8", input: 1_300),
      SpecHelp.summary_reply("Again.")) do
      chat = SpecHelp.turns(SpecHelp.chat_with, 6)
      chat.ask("Question 6")

      chat.ask("Question 7")
      SpecHelp.summaries(chat).size.should eq(1)

      chat.ask("Question 8")
      SpecHelp.summaries(chat).size.should eq(2)
    end
  end

  it "leaves out tool results the model already answered from in the turns it keeps, oldest first" do
    SpecHelp.with_server(SpecHelp.summary_reply("The summary.")) do
      chat = SpecHelp.chat_with(at: 60_000)
      3.times do |turn|
        chat.add_message(role: :user, content: "Question #{turn}")
        chat.add_message(role: :assistant, content: "y" * 5_000, input_tokens: 100)
      end
      chat.add_message(role: :user, content: "Question 3")
      3.times do |round|
        SpecHelp.add_call(chat, "call_#{round}")
        chat.add_message(role: :tool, content: "x" * 35_000, tool_call_id: "call_#{round}")
      end
      chat.add_message(role: :assistant, content: "Answer 3", input_tokens: 60_000)

      chat.complete

      view = CrystalLLM::Chat::Compaction.view(chat.messages)
      SpecHelp.contents(view.select(&.tool_result?)).should eq([SpecHelp::LEFT_OUT, SpecHelp::LEFT_OUT, "x" * 35_000])
      view.each_cons_pair { |first, after| after.role.should eq("tool") if first.tool_call? }
    end
  end

  it "records the summary in the usage ledger under the owner and instruments the compaction" do
    SpecHelp.with_server(SpecHelp.completion("Answer 6", input: 1_200),
      SpecHelp.summary_reply("The summary.", input: 300, output: 40)) do
      instrumenter = SpecHelp.instrumented
      chat = SpecHelp.turns(SpecHelp.chat_with, 6).with_owner(SpecHelp::ACCOUNT)

      chat.ask("Question 6")

      chat.usage_entries.size.should eq(2)
      chat.usage_entries.last.owner.should be(SpecHelp::ACCOUNT)
      chat.usage_entries.last.status.should eq("succeeded")
      chat.messages.last.tokens.input.should eq(300)
      chat.messages.last.tokens.output.should eq(40)
      SpecHelp.events(instrumenter, "usage.crystal_llm").size.should eq(2)
      SpecHelp.events(instrumenter, "compaction.crystal_llm").size.should eq(1)
    end
  end

  it "logs a summary that fails and keeps the answer" do
    SpecHelp.with_server(SpecHelp.completion("Answer 6", input: 1_200), SpecHelp.failure(500, "Boom")) do
      chat = SpecHelp.turns(SpecHelp.chat_with, 6)

      log = capture_log { chat.ask("Question 6").content.should eq("Answer 6") }

      SpecHelp.summaries(chat).should be_empty
      log.should contain("could not compact the conversation")
    end
  end

  it "leaves a turn waiting on tool calls alone" do
    SpecHelp.with_server(SpecHelp.completion("unused")) do
      chat = SpecHelp.turns(SpecHelp.chat_with, 6, input: 1_200)
      SpecHelp.add_call(chat, "call_1", 1_200)

      expect_raises(CrystalLLM::PendingToolCallsError) { chat.compact }
      SpecHelp.summaries(chat).should be_empty
    end
  end

  it "compacts between a tool round and the answer once the round measured the threshold" do
    SpecHelp.with_server(SpecHelp.summary_reply("The summary."), SpecHelp.completion("Answer 6", input: 1_300)) do |server|
      chat = SpecHelp.turns(SpecHelp.chat_with, 6, input: 1_200)
      chat.add_message(role: :user, content: "Question 6")
      SpecHelp.add_call(chat, "call_1", 1_250)
      chat.add_message(role: :tool, content: "found", tool_call_id: "call_1")

      chat.complete

      last = server.requests.last["messages"].as_a.last
      {last["role"], last["content"]}.should eq({"tool", "found"})
      SpecHelp.contents(chat.messages.last(2)).should eq(["The summary.", "Answer 6"])
    end
  end

  it "compacts before the answer of a turn that starts above the threshold, and pauses with pause_after" do
    SpecHelp.with_server(SpecHelp.summary_reply("The summary."), SpecHelp.completion("Answer 6")) do |server|
      chat = SpecHelp.turns(SpecHelp.chat_with(pause_after: true), 6, input: 1_200)

      paused = chat.ask("Question 6")

      paused.content.should eq("The summary.")
      paused.role.should eq("assistant")
      chat.messages.last.should be(paused)
      chat.complete.not_nil!.content.should eq("Answer 6")
      SpecHelp.sent(server.requests.last).last.should eq({"user", "Question 6"})
    end
  end

  it "writes the summary on another registry model, at that model's price" do
    SpecHelp.with_server(SpecHelp.completion("Answer 6", input: 1_200), anthropic: [SpecHelp.anthropic_summary]) do
      chat = SpecHelp.turns(SpecHelp.plain_chat.with_compaction(at: 1_000, model: SpecHelp::ANTHROPIC), 6)

      chat.ask("Question 6")

      chat.messages.last.content.should eq("The summary.")
      chat.messages.last.provider.should eq("anthropic")
      chat.usage_entries.last.provider.should eq("anthropic")
      chat.usage_entries.last.model.should eq(SpecHelp::ANTHROPIC)
      chat.usage_entries.last.cost.total.not_nil!.should be > 0
    end
  end

  it "names the model that writes the summary in compaction.crystal_llm" do
    SpecHelp.with_server(SpecHelp.completion("Answer 6", input: 1_200), anthropic: [SpecHelp.anthropic_summary]) do
      instrumenter = SpecHelp.instrumented
      chat = SpecHelp.turns(SpecHelp.plain_chat.with_compaction(at: 1_000, model: SpecHelp::ANTHROPIC), 6)
      expected = CrystalLLM::Models.resolve(SpecHelp::ANTHROPIC).first.id

      chat.ask("Question 6")

      event = SpecHelp.events(instrumenter, "compaction.crystal_llm").last
      event["provider"].should eq("anthropic")
      event["provider_class"].should eq("Anthropic")
      event["model"].should eq(expected)
      event["model_info"].as(CrystalLLM::Model).id.should eq(expected)
    end
  end

  it "takes the summary model as a Model from the registry" do
    SpecHelp.with_server(SpecHelp.completion("unused")) do
      claude = CrystalLLM.models.find(SpecHelp::ANTHROPIC, provider: :anthropic)
      chat = SpecHelp.plain_chat.with_compaction(at: 1_000, model: claude)

      chat.compaction.as(Hash)["model"].should eq({"id" => claude.id, "provider" => "anthropic"})
    end
  end

  it "streams the summary and caps its output" do
    SpecHelp.with_server(SpecHelp.completion("Answer 6", input: 1_200), SpecHelp.summary_reply("The summary.")) do |server|
      SpecHelp.turns(SpecHelp.chat_with, 6).ask("Question 6")

      server.requests.last["stream"].should eq(true)
      SpecHelp.output_caps(server.requests.last).should eq([CrystalLLM::Chat::Compaction::SUMMARY_ROOM])
    end
  end

  it "fits a covered tool result bigger than the summary model window into the summary request" do
    SpecHelp.with_server(SpecHelp.completion("Answer", input: 1_200), SpecHelp.summary_reply("The summary.")) do |server|
      window = CrystalLLM.models.find(SpecHelp::OPENAI, provider: :openai).context_window.not_nil!
      chat = SpecHelp.from_transcript(SpecHelp.chat_with)
      chat.add_message(role: :user, content: "Question 0")
      SpecHelp.add_call(chat, "call_0")
      chat.add_message(role: :tool, content: "x" * (window * 3), tool_call_id: "call_0")
      SpecHelp.turns(chat, 4)

      chat.ask("Question 5")

      SpecHelp.summaries(chat).size.should eq(1)
      server.requests.last.to_json.size.should be < (window - CrystalLLM::Chat::Compaction::SUMMARY_ROOM) * 2
    end
  end

  describe "with a summary model whose window is small" do
    it "leaves the summary part of the window and sends it the turns it covers" do
      SpecHelp.with_server(SpecHelp.summary_reply("The summary.")) do |server|
        model = SpecHelp.small_window_model
        chat = SpecHelp.turns(SpecHelp.from_transcript(SpecHelp.chat_with(at: 100_000, model: model)), 6)

        chat.compact

        SpecHelp.output_caps(server.requests.last).should eq([2_048])
        asked = SpecHelp.last_text(server.requests.last)
        asked.should contain("Question 0")
        asked.should contain("Question 1")
        asked.should_not contain(CrystalLLM::Chat::Compaction::EARLIER_LEFT_OUT)
      end
    end

    it "refuses on request to summarize turns that all had to be left out" do
      SpecHelp.with_server(SpecHelp.summary_reply("The summary.")) do |server|
        model = SpecHelp.small_window_model
        chat = SpecHelp.long_turns(SpecHelp.from_transcript(SpecHelp.chat_with(at: 100_000, model: model)), 6)

        expect_raises(CrystalLLM::ContextLengthExceededError) { chat.compact }
        SpecHelp.summaries(chat).should be_empty
        server.requests.should be_empty
      end
    end

    it "logs and skips a summary of turns that all had to be left out, keeping the answer" do
      SpecHelp.with_server(SpecHelp.completion("Answer 6", input: 120_000), SpecHelp.summary_reply("The summary.")) do |server|
        model = SpecHelp.small_window_model
        chat = SpecHelp.long_turns(SpecHelp.from_transcript(SpecHelp.chat_with(at: 100_000, model: model)), 6)

        log = capture_log { chat.ask("Question 6").content.should eq("Answer 6") }

        SpecHelp.summaries(chat).should be_empty
        server.requests.none? { |request| request["stream"]? == true }.should be_true
        log.should contain("could not compact the conversation")
      end
    end
  end

  describe "with a context budget and a summary model of its own" do
    it "sends the summary model old tool results left out as the budget left them out of the answers" do
      SpecHelp.with_server(SpecHelp.summary_reply("The summary.")) do |server|
        chat = SpecHelp.turns(SpecHelp.looked_up(SpecHelp.budgeted, 3), 3)

        chat.compact

        transcript = SpecHelp.last_text(server.requests.last)
        transcript.should contain(SpecHelp::LEFT_OUT)
        transcript.should contain("Result 2 ")
        transcript.scan("x" * 8_000).size.should eq(1)
        transcript.size.should be < 10_000 + 4_000
      end
    end

    it "leaves out of the transcript what the whole conversation left out, not just the covered turns" do
      SpecHelp.with_server(SpecHelp.summary_reply("The summary.")) do |server|
        chat = SpecHelp.looked_up(SpecHelp.budgeted, 3)
        chat.add_message(role: :user, content: "Question 3")
        chat.add_message(role: :assistant, content: "Answer 3 #{"y" * 5_000}", input_tokens: 100)

        chat.compact

        transcript = SpecHelp.last_text(server.requests.last)
        transcript.should_not contain("x" * 100)
        transcript.scan(SpecHelp::LEFT_OUT).size.should eq(3)
      end
    end

    it "keeps out of the transcript a result an earlier summary left out of the turns it kept" do
      SpecHelp.with_server(SpecHelp.summary_reply("The summary.")) do |server|
        chat = SpecHelp.looked_up(SpecHelp.budgeted, 1)
        marks = {CrystalLLM::Message::COMPACTION => {kept: 4, left_out: 3, from: 0}}
        chat.add_message(CrystalLLM::Message.new(role: :assistant, content: "Earlier summary.",
          raw_content: JSON.parse(marks.to_json)))
        SpecHelp.turns(chat, 2)

        chat.compact

        transcript = SpecHelp.last_text(server.requests.last)
        transcript.should contain(SpecHelp::LEFT_OUT)
        transcript.should contain("Answer 0")
        transcript.should_not contain("x" * 100)
      end
    end
  end

  describe "a summary that did not finish" do
    {
      "cut off at its output limit" => {"The summ", "length"},
      "stopped by a content filter" => {"The", "content_filter"},
      "empty"                       => {"", "stop"},
    }.each do |reason, (content, finish_reason)|
      it "is never stored when #{reason}, and compact raises" do
        SpecHelp.with_server(SpecHelp.summary_reply(content, finish_reason: finish_reason)) do
          chat = SpecHelp.turns(SpecHelp.chat_with(at: 100_000), 6)
          before = chat.messages.dup

          expect_raises(CrystalLLM::Error, /summary/) { chat.compact }
          chat.messages.should eq(before)
        end
      end
    end

    it "leaves history as it was during a turn, so the next turn edge tries again" do
      SpecHelp.with_server(SpecHelp.completion("Answer 6", input: 1_200),
        SpecHelp.summary_reply("The summ", finish_reason: "length"), SpecHelp.summary_reply("The summary."),
        SpecHelp.completion("Answer 7")) do
        chat = SpecHelp.turns(SpecHelp.from_transcript(SpecHelp.chat_with), 6)

        log = capture_log { chat.ask("Question 6").content.should eq("Answer 6") }
        SpecHelp.summaries(chat).should be_empty
        log.should contain("could not compact the conversation")

        chat.ask("Question 7").content.should eq("Answer 7")
        SpecHelp.summary_texts(chat).should eq(["The summary."])
      end
    end

    it "keeps the finish reason the summary came back with" do
      SpecHelp.with_server(SpecHelp.summary_reply("The summary.")) do
        SpecHelp.turns(SpecHelp.chat_with(at: 100_000), 6).compact.not_nil!.finish_reason.should eq("stop")
      end
    end
  end

  it "warns once and never compacts for a model with no window and no at:" do
    SpecHelp.with_server(SpecHelp.completion("Answer", input: 10**7), SpecHelp.completion("Again", input: 10**7)) do
      chat = SpecHelp::Tapped.new(model: "unlisted-model", provider: :openai, protocol: :chat_completions,
        assume_model_exists: true).with_compaction
      SpecHelp.turns(chat, 6)

      log = capture_log do
        chat.ask("Question 6")
        chat.ask("Question 7")
      end

      SpecHelp.summaries(chat).should be_empty
      log.scan("never compacts. Pass at:").size.should eq(1)
    end
  end

  it "refuses a summary model the registry does not have" do
    SpecHelp.with_server(SpecHelp.completion("unused")) do
      expect_raises(CrystalLLM::ModelNotFoundError) do
        SpecHelp.plain_chat.with_compaction(at: 1_000, model: "no-such-model")
      end
    end
  end

  it "compacts on request below the threshold where the provider has no compaction endpoint" do
    SpecHelp.with_server(SpecHelp.summary_reply("The summary.")) do
      instrumenter = SpecHelp.instrumented
      chat = SpecHelp.turns(SpecHelp.chat_with(at: 100_000), 6)

      chat.compact.not_nil!.compaction?.should be_true

      SpecHelp.events(instrumenter, "compaction.crystal_llm").size.should eq(1)
    end
  end

  it "compacts on request with its own instructions, without turning on automatic compaction" do
    SpecHelp.with_server(SpecHelp.summary_reply("The summary."), SpecHelp.completion("Answer 6", input: 1_000_000)) do |server|
      chat = SpecHelp.turns(SpecHelp.plain_chat, 6)

      summary = chat.compact(instructions: "Keep names.").not_nil!
      chat.ask("Question 6")

      summary.compaction?.should be_true
      SpecHelp.last_text(server.requests.first).should start_with("Keep names.")
      chat.compaction.should be_nil
      SpecHelp.summaries(chat).should eq([summary])
    end
  end

  it "compacts on request with the instructions it is given, over the ones from with_compaction" do
    SpecHelp.with_server(SpecHelp.summary_reply("The summary.")) do |server|
      chat = SpecHelp.turns(SpecHelp.chat_with(at: 100_000, instructions: "Keep dates."), 6)

      chat.compact(instructions: "Keep names.")

      SpecHelp.last_text(server.requests.first).should start_with("Keep names.")
    end
  end

  it "compacts on request on the model it is given" do
    SpecHelp.with_server(SpecHelp.completion("unused"), anthropic: [SpecHelp.anthropic_summary]) do
      summary = SpecHelp.turns(SpecHelp.plain_chat, 6).compact(model: SpecHelp::ANTHROPIC).not_nil!

      summary.model_id.should eq(SpecHelp::ANTHROPIC)
      summary.content.should eq("The summary.")
    end
  end

  it "refuses to compact on request with a model the registry does not have" do
    SpecHelp.with_server(SpecHelp.completion("unused")) do
      expect_raises(CrystalLLM::ModelNotFoundError) do
        SpecHelp.turns(SpecHelp.plain_chat, 6).compact(model: "no-such-model")
      end
    end
  end

  it "compacts on request everything before the latest turn, however few turns there are" do
    SpecHelp.with_server(SpecHelp.summary_reply("The summary.")) do |server|
      chat = SpecHelp.turns(SpecHelp.from_transcript(SpecHelp.chat_with(at: 100_000)), 2)

      chat.compact.not_nil!.compaction?.should be_true

      SpecHelp.last_text(server.requests.last).should contain("Question 0")
      SpecHelp.last_text(server.requests.last).should_not contain("Question 1")
      SpecHelp.contents(CrystalLLM::Chat::Compaction.view(chat.messages)).first(3).should eq(
        [SpecHelp.stands_in, CrystalLLM::Chat::Compaction::ACKNOWLEDGED, "Question 1"])
    end
  end

  it "answers a steering message queued while the summary after the answer is written" do
    SpecHelp.with_server(SpecHelp.completion("unused")) do |server|
      chat = SpecHelp.turns(SpecHelp.chat_with, 6)
      server.replies = [
        SpecHelp.completion("Answer 6", input: 1_200),
        Proc(FakeLLM::Reply).new { chat.queue("Also check the dates"); SpecHelp.summary_reply("The summary.") },
        SpecHelp.completion("Dates checked", input: 600),
      ] of SpecHelp::Reply

      chat.ask("Question 6").content.should eq("Dates checked")

      chat.queued_messages.should be_empty
      SpecHelp.contents(chat.messages.last(3)).should eq(["The summary.", "Also check the dates", "Dates checked"])
      SpecHelp.sent(server.requests.last).last.should eq({"user", "Also check the dates"})
    end
  end

  it "answers a steering message queued while the summary after the answer fails" do
    SpecHelp.with_server(SpecHelp.completion("unused")) do |server|
      chat = SpecHelp.turns(SpecHelp.chat_with, 6)
      server.replies = [
        SpecHelp.completion("Answer 6", input: 1_200),
        Proc(FakeLLM::Reply).new { chat.queue("Also check the dates"); SpecHelp.failure(400, "Bad request") },
        SpecHelp.failure(400, "Bad request"),
        SpecHelp.completion("Dates checked", input: 600),
      ] of SpecHelp::Reply

      chat.ask("Question 6").content.should eq("Dates checked")

      chat.queued_messages.should be_empty
      SpecHelp.summaries(chat).should be_empty
    end
  end

  describe "naming where an attachment is" do
    it "names the file alone without a file store" do
      SpecHelp.with_server(SpecHelp.summary_reply("The summary.")) do |server|
        SpecHelp.chat_with_image.compact

        SpecHelp.last_text(server.requests.last).should contain("Attached: ruby.png\n")
      end
    end

    it "names the file alone when the file store fails, and says so in the log" do
      SpecHelp.with_server(SpecHelp.summary_reply("The summary.")) do |server|
        chat = SpecHelp.chat_with_image.with_file_store(SpecHelp::FailingStore.new(IO::Error.new("disk full")))

        log = capture_log { chat.compact }

        SpecHelp.last_text(server.requests.last).should contain("Attached: ruby.png\n")
        log.should contain("IO::Error")
      end
    end
  end

  it "compacts between rounds of a turn that starts from a queued message" do
    SpecHelp.with_server(SpecHelp.completion("Hello")) do
      chat = SpecHelp.chat_with
      chat.queue("Hi")

      chat.complete.not_nil!.content.should eq("Hello")
    end
  end

  it "names where an attachment is in the chat files in the summary request" do
    SpecHelp.with_server(SpecHelp.summary_reply("The summary.")) do |server|
      SpecHelp.chat_with_image.with_file_store(:memory).compact

      SpecHelp.last_text(server.requests.last).should match(/ruby\.png \(\S*ruby\.png in this chat's files\)/)
    end
  end

  describe "between the tool rounds of a long turn" do
    it "leaves out results the model already answered from, then goes on, without a summary" do
      calls = ChatSpec.script(SpecHelp::Scripted.call_reply("call_1", 100),
        SpecHelp::Scripted.call_reply("call_2", 20_000), SpecHelp::Scripted.call_reply("call_3", 21_000),
        SpecHelp::Scripted.answer_reply("Done", 21_500))
      chat = SpecHelp::Scripted.chat

      chat.ask("Look it all up").content.should eq("Done")

      calls.count { |call| SpecHelp::Scripted.summary?(call) }.should eq(0)
      chat.messages.count(&.compaction?).should eq(1)
      SpecHelp::Scripted.results(calls[2]).should eq([SpecHelp::LEFT_OUT, "x" * 15_000])
      SpecHelp::Scripted.results(calls[3]).first.should eq(SpecHelp::LEFT_OUT)
      SpecHelp::Scripted.results(calls[3]).last.should eq("x" * 15_000)
    end

    it "summarizes the turns before the running one when leaving results out is not enough" do
      calls = ChatSpec.script(SpecHelp::Scripted.call_reply("call_1", 100),
        SpecHelp::Scripted.call_reply("call_2", 20_000), SpecHelp::Scripted.answer_reply("The summary.", 9_000),
        SpecHelp::Scripted.answer_reply("Done", 9_500))
      chat = SpecHelp::Scripted.chat(2)

      chat.ask("Look it all up").content.should eq("Done")

      calls.map { |call| SpecHelp::Scripted.summary?(call) }.should eq([false, false, true, false])
      sent = calls.last.messages
      sent.join(&.content.to_s).should_not contain("y" * 100)
      SpecHelp.contents(sent).should contain("Look it all up")
      SpecHelp::Scripted.results(calls.last).should eq([SpecHelp::LEFT_OUT, "x" * 15_000])
      sent.each_cons_pair { |first, after| after.role.should eq("tool") if first.tool_call? }
    end
  end

  describe "with pause_after between the tool rounds of a long turn" do
    it "returns the summary written between rounds and goes on when completed" do
      calls = ChatSpec.script(SpecHelp::Scripted.call_reply("call_1", 100),
        SpecHelp::Scripted.call_reply("call_2", 20_000), SpecHelp::Scripted.answer_reply("The summary.", 9_000),
        SpecHelp::Scripted.answer_reply("Done", 9_500))
      chat = SpecHelp::Scripted.chat(2, pause_after: true)

      paused = chat.ask("Look it all up")

      paused.content.should eq("The summary.")
      paused.compaction?.should be_true
      calls.size.should eq(3)
      chat.complete.not_nil!.content.should eq("Done")
    end

    it "counts the tool rounds of the whole turn across a steering message after the summary" do
      ChatSpec.script
      chat = SpecHelp::Scripted.chat(2).with_tool_options(rounds: 2)
      summary = Proc(ChatSpec::Call, CrystalLLM::Message).new do |_call|
        chat.queue("Look again")
        SpecHelp::Scripted.answer_reply("The summary.", 9_000)
      end
      ChatSpec.script(SpecHelp::Scripted.call_reply("call_1", 100), SpecHelp::Scripted.answer_reply("Found it", 20_000),
        summary, SpecHelp::Scripted.call_reply("call_2", 100), SpecHelp::Scripted.call_reply("call_3", 100),
        SpecHelp::Scripted.answer_reply("Done", 100))

      expect_raises(CrystalLLM::ToolRoundLimitError) { chat.ask("Look it up") }
      chat.messages.count(&.tool_result?).should eq(2)
    end
  end

  describe "callbacks that raise" do
    it "raises a callback error after the summary before the answer is stored, without answering" do
      SpecHelp.with_server(SpecHelp.summary_reply("The summary."), SpecHelp.completion("Answer 6")) do |server|
        chat = SpecHelp.turns(SpecHelp.chat_with, 6, input: 1_200)
        chat.after_message { |message| raise CrystalLLM::Error.new("Callback failed") if message.compaction? }

        expect_raises(CrystalLLM::Error, "Callback failed") { chat.ask("Question 6") }
        server.requests.size.should eq(1)
      end
    end

    it "raises a too-long error from a callback after the reply is stored, without asking again" do
      SpecHelp.with_server(SpecHelp.completion("Answer 3"), SpecHelp.summary_reply("The summary."),
        SpecHelp.completion("Answer again")) do |server|
        chat = SpecHelp.turns(SpecHelp.chat_with(at: 100_000), 3)
        chat.after_message do |message|
          raise CrystalLLM::ContextLengthExceededError.new("Too long for the archive") if message.content == "Answer 3"
        end

        expect_raises(CrystalLLM::ContextLengthExceededError, /archive/) { chat.ask("Question 3") }
        server.requests.size.should eq(1)
        SpecHelp.summaries(chat).should be_empty
      end
    end
  end

  describe "a too-long error the provider never sent" do
    it "raises one from a before_request hook without compacting" do
      SpecHelp.with_server(SpecHelp.summary_reply("The summary."), SpecHelp.completion("Answer 3")) do |server|
        chat = SpecHelp.turns(SpecHelp.chat_with(at: 100_000), 3)
        raised = false
        chat.before_request do |payload|
          unless raised
            raised = true
            raise CrystalLLM::ContextLengthExceededError.new("Too long for the gateway")
          end
          payload
        end

        expect_raises(CrystalLLM::ContextLengthExceededError, /gateway/) { chat.ask("Question 3") }
        server.requests.should be_empty
        SpecHelp.summaries(chat).should be_empty
      end
    end

    it "raises one from a stream block without asking again" do
      SpecHelp.with_server(SpecHelp.summary_reply("Answer 3"), SpecHelp.summary_reply("The summary.")) do |server|
        chat = SpecHelp.turns(SpecHelp.chat_with(at: 100_000), 3)

        expect_raises(CrystalLLM::ContextLengthExceededError, /to show/) do
          chat.ask("Question 3") { |_chunk| raise CrystalLLM::ContextLengthExceededError.new("Too long to show") }
        end
        server.requests.size.should eq(1)
      end
    end
  end

  it "keeps the turns it planned to keep when a message lands while the summary is written" do
    SpecHelp.with_server(SpecHelp.completion("unused")) do |server|
      chat = SpecHelp.turns(SpecHelp.chat_with(at: 100_000), 3)
      server.replies = [Proc(FakeLLM::Reply).new do
        chat.add_message(role: :user, content: "Staged")
        SpecHelp.summary_reply("The summary.")
      end] of SpecHelp::Reply

      chat.compact

      SpecHelp.contents(CrystalLLM::Chat::Compaction.view(chat.messages)).skip(2).should eq(
        ["Question 2", "Answer 2 #{"detail " * 20}", "Staged"])
    end
  end

  describe "headers from with_headers" do
    it "go to a summary model on the chat own provider" do
      SpecHelp.with_server(SpecHelp.summary_reply("The summary.")) do |server|
        chat = SpecHelp.turns(SpecHelp.chat_with(at: 100_000).with_headers({"X-Gateway-Key" => "gateway-secret"}), 3)

        chat.compact

        server.openai.map(&.headers["X-Gateway-Key"]?).should eq(["gateway-secret"])
      end
    end

    it "never go to a summary model on another provider" do
      SpecHelp.with_server(SpecHelp.completion("unused"), anthropic: [SpecHelp.anthropic_summary]) do |server|
        chat = SpecHelp.turns(SpecHelp.chat_with(at: 100_000).with_headers({"X-Gateway-Key" => "gateway-secret"}), 3)

        chat.compact(model: SpecHelp::ANTHROPIC)

        server.anthropic.map(&.headers["X-Gateway-Key"]?).should eq([nil])
      end
    end
  end

  describe "a request the provider refuses as too long" do
    it "compacts everything before the latest turn and sends it once more" do
      SpecHelp.with_server(SpecHelp.too_long, SpecHelp.summary_reply("The summary."),
        SpecHelp.completion("Answer 3")) do |server|
        chat = SpecHelp.turns(SpecHelp.chat_with(at: 100_000), 3)

        chat.ask("Question 3").content.should eq("Answer 3")

        SpecHelp.summaries(chat).size.should eq(1)
        SpecHelp.first_text(server.requests[1]).should contain("Write a summary of the conversation")
        SpecHelp.sent(server.requests.last).should eq([{"user", SpecHelp.stands_in},
                                                       {"assistant", CrystalLLM::Chat::Compaction::ACKNOWLEDGED},
                                                       {"user", "Question 3"}])
      end
    end

    it "compacts and sends it once more while streaming" do
      SpecHelp.with_server(SpecHelp.too_long, SpecHelp.summary_reply("The summary."), SpecHelp.summary_reply("Answer 3")) do
        chunks = [] of String?
        chat = SpecHelp.turns(SpecHelp.chat_with(at: 100_000), 3)

        chat.ask("Question 3") { |chunk| chunks << chunk.content }.content.should eq("Answer 3")
        chunks.join.should eq("Answer 3")
      end
    end

    it "raises the refusal when there is nothing before the latest turn to compact" do
      SpecHelp.with_server(SpecHelp.too_long, SpecHelp.completion("Never sent")) do
        chat = SpecHelp.chat_with(at: 100_000)

        expect_raises(CrystalLLM::ContextLengthExceededError, /128000/) { chat.ask("Question 0") }
        SpecHelp.summaries(chat).should be_empty
      end
    end

    it "raises the first refusal when the request is still too long after compacting" do
      SpecHelp.with_server(SpecHelp.too_long, SpecHelp.summary_reply("The summary."), SpecHelp.too_long(64_000),
        SpecHelp.completion("Never sent")) do
        chat = SpecHelp.turns(SpecHelp.chat_with(at: 100_000), 3)

        expect_raises(CrystalLLM::ContextLengthExceededError, /128000/) { chat.ask("Question 3") }
      end
    end

    it "raises the refusal when the summary fails" do
      SpecHelp.with_server(SpecHelp.too_long, SpecHelp.failure(400, "Bad request")) do
        chat = SpecHelp.turns(SpecHelp.chat_with(at: 100_000), 3)

        log = capture_log do
          expect_raises(CrystalLLM::ContextLengthExceededError, /128000/) { chat.ask("Question 3") }
        end
        log.should contain("refused as too long")
      end
    end

    it "raises a callback error once the summary is stored, without sending the request again" do
      SpecHelp.with_server(SpecHelp.too_long, SpecHelp.summary_reply("The summary."),
        SpecHelp.completion("Never sent")) do |server|
        chat = SpecHelp.turns(SpecHelp.chat_with(at: 100_000), 3)
        chat.after_message { |message| raise CrystalLLM::Error.new("Callback failed") if message.compaction? }

        expect_raises(CrystalLLM::Error, "Callback failed") { chat.ask("Question 3") }
        server.requests.size.should eq(2)
      end
    end

    it "raises the refusal at once without compaction" do
      SpecHelp.with_server(SpecHelp.too_long, SpecHelp.summary_reply("The summary.")) do
        chat = SpecHelp.turns(SpecHelp.plain_chat, 3)

        expect_raises(CrystalLLM::ContextLengthExceededError) { chat.ask("Question 3") }
        SpecHelp.summaries(chat).should be_empty
      end
    end
  end

  it "has nothing to compact on request before the latest turn" do
    SpecHelp.with_server(SpecHelp.completion("unused")) do
      chat = SpecHelp.turns(SpecHelp.chat_with, 1)

      chat.compact.should be_nil
      SpecHelp.summaries(chat).should be_empty
    end
  end

  it "stops the turn when cancelled during the summary before the answer" do
    SpecHelp.with_server(SpecHelp.completion("unused")) do |server|
      chat = SpecHelp.turns(SpecHelp.chat_with, 6, input: 1_200)
      server.replies = [
        Proc(FakeLLM::Reply).new { chat.cancel; SpecHelp.summary_reply("The summary.") },
        SpecHelp.completion("Answer 6"),
      ] of SpecHelp::Reply

      expect_raises(CrystalLLM::CancelledError) { chat.ask("Question 6") }

      SpecHelp.summaries(chat).should be_empty
      chat.messages.last.role.should eq("user")
      chat.messages.last.content.should eq("Question 6")
      chat.cancelled?.should be_false
      server.requests.none? { |request| request["stream"]?.nil? }.should be_true
    end
  end

  describe "a summary whose model fails" do
    it "writes a summary of its own model on the chat's fallback, from a transcript, at once" do
      SpecHelp.with_server(SpecHelp.completion("Answer 6", input: 1_200), SpecHelp.unavailable,
        anthropic: [SpecHelp.anthropic_summary]) do |server|
        seen = [] of {Symbol, String, String?}
        claude = CrystalLLM::Models.resolve(SpecHelp::ANTHROPIC).first.id
        chat = SpecHelp.turns(SpecHelp.chat_with, 6).with_owner(SpecHelp::ACCOUNT).with_fallbacks(SpecHelp::ANTHROPIC)
        SpecHelp.watch_fallbacks(chat, seen)

        chat.ask("Question 6")

        server.requests.size.should eq(2)
        summary = SpecHelp.summaries(chat).last
        {summary.content, summary.provider, summary.model_id}.should eq(
          {"The summary.", "anthropic", SpecHelp::ANTHROPIC})
        summary.stood_in?.should be_true
        entry = chat.usage_entries.last
        {entry.provider, entry.model, entry.status}.should eq({"anthropic", SpecHelp::ANTHROPIC, "succeeded"})
        entry.owner.should be(SpecHelp::ACCOUNT)
        seen.should eq([{:before, SpecHelp::OPENAI, claude}, {:after, claude, nil}])
      end
    end

    it "writes a summary of another model on the chat's fallbacks, in order" do
      SpecHelp.with_server(SpecHelp.completion("Answer 6", input: 1_200), SpecHelp.unavailable,
        SpecHelp.summary_reply("The summary."), anthropic: [SpecHelp.overloaded]) do |server|
        chat = SpecHelp.turns(SpecHelp.plain_chat.with_compaction(at: 1_000, model: SpecHelp::ANTHROPIC), 6)
          .with_fallbacks(SpecHelp::SECOND, CrystalLLM.models.find(SpecHelp::THIRD, provider: :openai))

        chat.ask("Question 6")

        server.requests.map(&.["model"]).should eq([SpecHelp::OPENAI, SpecHelp::SECOND, SpecHelp::THIRD])
        SpecHelp.summaries(chat).last.content.should eq("The summary.")
        SpecHelp.summaries(chat).last.provider.should eq("openai")
        chat.usage_entries.last.provider.should eq("openai")
      end
    end

    it "starts a summary of its own model on the fallback that took over the turn" do
      SpecHelp.with_server(SpecHelp.unavailable,
        anthropic: [SpecHelp.anthropic_answer("Answer 6", 1_200), SpecHelp.anthropic_summary]) do |server|
        instrumenter = SpecHelp.instrumented
        chat = SpecHelp.turns(SpecHelp.chat_with, 6).with_fallbacks(SpecHelp::ANTHROPIC)

        chat.ask("Question 6")

        server.requests.size.should eq(1)
        server.anthropic.size.should eq(2)
        SpecHelp.summaries(chat).last.content.should eq("The summary.")
        SpecHelp.summaries(chat).last.provider.should eq("anthropic")
        event = SpecHelp.events(instrumenter, "compaction.crystal_llm").last
        event["provider"].should eq("anthropic")
        event["model"].should eq(CrystalLLM::Models.resolve(SpecHelp::ANTHROPIC).first.id)
      end
    end

    it "leaves a summary a fallback wrote when an after_fallback callback raises" do
      SpecHelp.with_server(SpecHelp.unavailable, anthropic: [SpecHelp.anthropic_summary]) do |server|
        calls = 0
        chat = SpecHelp.turns(SpecHelp.chat_with, 6).with_fallbacks(SpecHelp::ANTHROPIC, SpecHelp::SECOND)
        chat.after_fallback do
          calls += 1
          raise CrystalLLM::RateLimitError.new("From the callback") if calls == 1
        end

        expect_raises(CrystalLLM::RateLimitError, "From the callback") { chat.compact }
        calls.should eq(1)
        server.anthropic.size.should eq(1)
        server.requests.map(&.["model"]).should eq([SpecHelp::OPENAI])
        SpecHelp.summary_texts(chat).should eq(["The summary."])
      end
    end

    it "finishes the fallback with the stored summary when an after_message callback raises" do
      SpecHelp.with_server(SpecHelp.unavailable, anthropic: [SpecHelp.anthropic_summary]) do |server|
        seen = [] of {Symbol, String, String?}
        claude = CrystalLLM::Models.resolve(SpecHelp::ANTHROPIC).first.id
        chat = SpecHelp.turns(SpecHelp.chat_with, 6).with_fallbacks(SpecHelp::ANTHROPIC)
        SpecHelp.watch_fallbacks(chat, seen)
        chat.after_message { |message| raise CrystalLLM::Error.new("From the callback") if message.compaction? }

        expect_raises(CrystalLLM::Error, "From the callback") { chat.compact }
        SpecHelp.summary_texts(chat).should eq(["The summary."])
        seen.should eq([{:before, SpecHelp::OPENAI, claude}, {:after, claude, nil}])
        server.anthropic.size.should eq(1)
      end
    end

    it "reports the stored summary and the fallback that wrote it" do
      SpecHelp.with_server(SpecHelp.unavailable, anthropic: [SpecHelp.anthropic_summary]) do
        instrumenter = SpecHelp.instrumented
        finished = [] of CrystalLLM::Fallback
        chat = SpecHelp.turns(SpecHelp.chat_with, 6).with_fallbacks(SpecHelp::ANTHROPIC)
        chat.after_fallback { |fallback| finished << fallback }

        chat.compact

        finished.first.response.should be(SpecHelp.summaries(chat).last)
        finished.first.response.not_nil!.stood_in?.should be_true
        event = SpecHelp.events(instrumenter, "compaction.crystal_llm").last
        event["provider"].should eq("anthropic")
        event["provider_class"].should eq("Anthropic")
        event["model_info"].as(CrystalLLM::Model).provider.should eq("anthropic")
        event["model"].should eq(event["model_info"].as(CrystalLLM::Model).id)
      end
    end

    it "raises an error from a fallback callback during a turn instead of logging it" do
      SpecHelp.with_server(SpecHelp.completion("Answer 6", input: 1_200), SpecHelp.unavailable,
        anthropic: [SpecHelp.overloaded]) do
        chat = SpecHelp.turns(SpecHelp.chat_with, 6).with_fallbacks(SpecHelp::ANTHROPIC)
        chat.after_fallback { raise CrystalLLM::Error.new("From the callback") }

        expect_raises(CrystalLLM::Error, "From the callback") { chat.ask("Question 6") }
        SpecHelp.summaries(chat).should be_empty
      end
    end

    it "raises an error from a fallback callback while recovering from a refusal" do
      SpecHelp.with_server(SpecHelp.too_long, SpecHelp.unavailable, anthropic: [SpecHelp.overloaded]) do
        chat = SpecHelp.turns(SpecHelp.chat_with(at: 100_000), 3).with_fallbacks(SpecHelp::ANTHROPIC)
        chat.before_fallback { |fallback| raise CrystalLLM::Error.new("From the callback") if fallback.to }

        expect_raises(CrystalLLM::Error, "From the callback") { chat.ask("Question 3") }
      end
    end

    it "writes from a transcript on its own model when no fallback can be used" do
      SpecHelp.with_server(SpecHelp.completion("Answer 6", input: 1_200), SpecHelp.unavailable,
        SpecHelp.summary_reply("The summary.")) do
        chat = SpecHelp.turns(SpecHelp.chat_with, 6).with_fallbacks("no-such-model")

        log = capture_log { chat.ask("Question 6") }

        summary = SpecHelp.summaries(chat).last
        summary.content.should eq("The summary.")
        summary.provider.should eq("openai")
        summary.stood_in?.should be_false
        log.should contain("could not write a summary in place")
        log.scan("skipped fallback no-such-model").size.should eq(1)
      end
    end

    it "logs and keeps the answer when every fallback fails too, telling each fallback callback" do
      SpecHelp.with_server(SpecHelp.completion("Answer 6", input: 1_200), SpecHelp.unavailable,
        anthropic: [SpecHelp.overloaded]) do
        seen = [] of {Symbol, String, String?}
        chat = SpecHelp.turns(SpecHelp.chat_with, 6).with_fallbacks(SpecHelp::ANTHROPIC)
        SpecHelp.watch_fallbacks(chat, seen)

        log = capture_log { chat.ask("Question 6").content.should eq("Answer 6") }

        SpecHelp.summaries(chat).should be_empty
        seen.last.should eq({:after, CrystalLLM::Models.resolve(SpecHelp::ANTHROPIC).first.id,
                             "CrystalLLM::OverloadedError"})
        log.should contain("could not compact the conversation (CrystalLLM::OverloadedError)")
      end
    end
  end

  describe "a cancel while a summary is being written" do
    it "stops the turn from the summary written in place, without a transcript" do
      SpecHelp.with_server(SpecHelp.completion("Answer 6")) do |server|
        chat = SpecHelp.turns(SpecHelp.chat_with, 6, input: 1_200)
        chat.before_in_place_request = Proc(Nil).new { raise CrystalLLM::CancelledError.new }

        expect_raises(CrystalLLM::CancelledError) { chat.ask("Question 6") }
        server.requests.should be_empty
      end
    end

    it "stops a request refused as too long, without sending it again" do
      SpecHelp.with_server(SpecHelp.too_long) do |server|
        chat = SpecHelp.turns(SpecHelp.from_transcript(SpecHelp.chat_with(at: 100_000)), 3)
        chat.before_summary_request = Proc(Nil).new { raise CrystalLLM::CancelledError.new }

        expect_raises(CrystalLLM::CancelledError) { chat.ask("Question 3") }
        server.requests.size.should eq(1)
      end
    end

    it "stops compact while it names where an attachment is" do
      SpecHelp.with_server(SpecHelp.summary_reply("The summary.")) do
        chat = SpecHelp.chat_with_image.with_file_store(SpecHelp::FailingStore.new(CrystalLLM::CancelledError.new))

        expect_raises(CrystalLLM::CancelledError) { chat.compact }
      end
    end
  end

  it "pauses on the summary after the answer with pause_after, leaving steering for the next call" do
    SpecHelp.with_server(SpecHelp.completion("unused")) do |server|
      chat = SpecHelp.turns(SpecHelp.chat_with(pause_after: true), 6)
      server.replies = [
        SpecHelp.completion("Answer 6", input: 1_200),
        Proc(FakeLLM::Reply).new { chat.queue("Also check the dates"); SpecHelp.summary_reply("The summary.") },
        SpecHelp.completion("Dates checked", input: 600),
      ] of SpecHelp::Reply

      paused = chat.ask("Question 6")

      paused.content.should eq("The summary.")
      paused.compaction?.should be_true
      chat.queued_messages.map(&.content).should eq(["Also check the dates"])
      chat.complete.not_nil!.content.should eq("Dates checked")
    end
  end

  it "leaves steering queued when the summary after the answer is cancelled" do
    SpecHelp.with_server(SpecHelp.completion("unused")) do |server|
      chat = SpecHelp.turns(SpecHelp.chat_with, 6)
      server.replies = [
        SpecHelp.completion("Answer 6", input: 1_200),
        Proc(FakeLLM::Reply).new do
          chat.queue("Also check the dates")
          chat.cancel
          SpecHelp.summary_reply("The summary.")
        end,
        SpecHelp.completion("Dates checked"),
      ] of SpecHelp::Reply

      chat.ask("Question 6").content.should eq("Answer 6")
      chat.queued_messages.map(&.content).should eq(["Also check the dates"])
      SpecHelp.summaries(chat).should be_empty
    end
  end

  it "leaves a cancelled summary out and keeps the answer" do
    SpecHelp.with_server(SpecHelp.completion("unused")) do |server|
      chat = SpecHelp.turns(SpecHelp.chat_with, 6)
      server.replies = [
        SpecHelp.completion("Answer 6", input: 1_200),
        Proc(FakeLLM::Reply).new { chat.cancel; SpecHelp.summary_reply("The summary.") },
      ] of SpecHelp::Reply

      chat.ask("Question 6").content.should eq("Answer 6")
      SpecHelp.summaries(chat).should be_empty
    end
  end

  describe "with a cost limit" do
    it "leaves the summary to the next turn once the answer spent the limit" do
      SpecHelp.with_server(SpecHelp.completion("Answer 6", input: 1_200), SpecHelp.summary_reply("The summary.")) do |server|
        chat = SpecHelp.turns(SpecHelp.chat_with, 6).with_tool_options(cost: 0.000001)

        chat.ask("Question 6").content.should eq("Answer 6")
        SpecHelp.summaries(chat).should be_empty
        server.requests.size.should eq(1)
      end
    end

    it "writes no summary from a transcript once the one in place spent the limit" do
      SpecHelp.with_server(SpecHelp.completion("Answer 6", input: 1_200), SpecHelp.summary_reply("The summary.")) do |server|
        chat = SpecHelp.turns(SpecHelp.chat_with, 6).with_tool_options(cost: 0.5)
        chat.instead_of_in_place = -> { SpecHelp.spend(chat, 1) }

        chat.ask("Question 6").content.should eq("Answer 6")
        chat.in_place_count.should eq(1)
        SpecHelp.summaries(chat).should be_empty
        server.requests.size.should eq(1)
      end
    end

    it "hands the summary to no fallback once its attempt spent the limit" do
      SpecHelp.with_server(SpecHelp.completion("Answer 6", input: 1_200)) do
        seen = 0
        chat = SpecHelp.turns(SpecHelp.chat_with, 6).with_tool_options(cost: 0.5).with_fallbacks(SpecHelp::ANTHROPIC)
        chat.before_fallback { seen += 1 }
        chat.before_writing = Proc(Nil).new do
          SpecHelp.spend(chat, 1)
          raise CrystalLLM::RateLimitError.new("busy")
        end

        chat.ask("Question 6").content.should eq("Answer 6")
        chat.written_count.should eq(1)
        seen.should eq(0)
      end
    end

    it "does not limit a summary asked for with compact" do
      SpecHelp.with_server(SpecHelp.completion("Answer 6"), SpecHelp.summary_reply("The summary.")) do
        chat = SpecHelp.turns(SpecHelp.chat_with(at: 100_000), 6).with_tool_options(cost: 0.000001)
        chat.instead_of_in_place = -> { SpecHelp.spend(chat, 1) }
        chat.ask("Question 6")

        chat.compact.not_nil!.content.should eq("The summary.")
      end
    end
  end
end
