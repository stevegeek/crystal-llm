# ported from spec/ruby_llm/chat_fallbacks_spec.rb @ ruby_llm 2.3.0.
# ruby_llm stubs model resolution and each provider's `complete`; here the
# models "primary-model", "fallback-model", and "second-fallback-model" are
# "scripted-1", "scripted-2", and "scripted-3" of the scripted provider,
# whose script answers each attempt in turn, and an example that moves to
# another provider moves to the fake one ("fake-2"), on a local server. A
# fallback that cannot be used is a model the registry lacks, or one of a
# provider without its key (OpenAI). ruby_llm's `Faraday::TimeoutError` is
# an `IO::TimeoutError`, and the retries a fallback leaves out are asked for
# through `Transport::Connection::FALLBACK`. Every upstream example is ported.

require "./spec_helper"
require "./support/chat_helpers"

module ChatFallbacksSpec
  # A run that reports one kind of error as an interruption.
  class ClaimLost < Exception
  end

  class ClaimRun < CrystalLLM::Chat::Run
    def interrupted_by?(error : Exception) : Bool
      error.is_a?(ClaimLost)
    end
  end

  def self.reply(content : String, model : String? = nil, *, input : Int32? = nil,
                 output : Int32? = nil) : CrystalLLM::Message
    CrystalLLM::Message.new(role: :assistant, content: content, model: model, input_tokens: input,
      output_tokens: output)
  end

  def self.streaming(chunk : String, model : String, &block : -> CrystalLLM::Message) : ChatSpec::Reply
    Proc(ChatSpec::Call, CrystalLLM::Message).new do |call|
      call.on_chunk.try(&.call(CrystalLLM::Chunk.new(role: "assistant", content: chunk, model: model)))
      block.call
    end
  end

  # Raises *error* once a request that got a reply is reported.
  class RaisingInstrumenter < CrystalLLM::Instrumenter
    def initialize(@error : Exception)
    end

    def instrument(name : String, payload : CrystalLLM::Support::Instrumentation::Payload,
                   &block : CrystalLLM::Support::Instrumentation::Payload -> T) : T forall T
      result = block.call(payload)
      raise @error if name == "chat.crystal_llm" && payload["response"]?
      result
    end
  end

  def self.raise_after_reply(error : Exception) : Nil
    CrystalLLM.config.instrumenter = RaisingInstrumenter.new(error)
  end

  # The scripted model *id* with *fields* of its own.
  def self.model(id : String, **fields) : CrystalLLM::Model
    CrystalLLM::Model.new(FakeLLM.model(id).to_h.merge(CrystalLLM::Support::JSONValue.object(**fields))
      .merge({"provider" => JSON::Any.new("scripted")}))
  end

  def self.models(calls : Array(ChatSpec::Call)) : Array(String)
    calls.map(&.model.id)
  end
end

describe CrystalLLM::Chat do
  it "stores ordered fallback models" do
    ChatSpec.script
    chat = ChatSpec.scripted_chat

    chat.with_fallbacks("scripted-2", CrystalLLM::Models.find("scripted-3"))

    chat.fallbacks.map(&.id).should eq(%w[scripted-2 scripted-3])
    chat.fallbacks.last.provider.should eq("scripted")
    chat.fallback_errors.should eq(CrystalLLM::Fallback::DEFAULT_ERRORS)
  end

  it "clears fallback models with with_fallbacks(nil)" do
    ChatSpec.script
    chat = ChatSpec.scripted_chat.with_fallbacks("scripted-2", on: [CrystalLLM::RateLimitError] of Exception.class)

    chat.with_fallbacks(nil)

    chat.fallbacks.should be_empty
    chat.fallback_errors.should eq(CrystalLLM::Fallback::DEFAULT_ERRORS)
  end

  it "falls back on transient errors and restores the primary model" do
    ChatSpec.script(CrystalLLM::ServiceUnavailableError.new("primary down"),
      ChatFallbacksSpec.reply("from fallback", "scripted-2"))
    chat = ChatSpec.scripted_chat.with_fallbacks("scripted-2")
    primary_model = chat.model
    primary_provider = chat.provider

    chat.ask_later("Hello")
    response = chat.generate

    response.content.should eq("from fallback")
    chat.model.should eq(primary_model)
    chat.provider.should be(primary_provider)
    chat.messages.last.model_id.should eq("scripted-2")
  end

  it "links failed fallback attempts to the response they ultimately produce" do
    ChatSpec.with_server(FakeLLM.error(503, "primary down"),
      FakeLLM.message("from fallback", model: "fake-2", input: 4, output: 2)) do |requests|
      CrystalLLM.config.max_retries = 0
      chat = CrystalLLM.chat(model: "fake-1").with_fallbacks("fake-2")

      response = chat.ask("Hello")

      entries = response.crystal_llm_usage_entries
      entries.map(&.status).should eq(%w[failed succeeded])
      entries.map(&.model).should eq(%w[fake-1 fake-2])
      entries.all?(&.message.same?(response)).should be_true
      chat.usage_entries.should eq(entries)
      response.tokens.to_h.should eq({"input_tokens" => 4, "output_tokens" => 2})
      response.responds_to?(:usage).should be_false
      chat.tokens.to_h.should eq({"input_tokens" => 4, "output_tokens" => 2})
      chat.responds_to?(:usage).should be_false
      requests.size.should eq(2)
    end
  end

  it "tries fallback models in order" do
    calls = ChatSpec.script(CrystalLLM::RateLimitError.new("primary rate limited"),
      CrystalLLM::OverloadedError.new("fallback overloaded"), ChatFallbacksSpec.reply("second fallback"))
    chat = ChatSpec.scripted_chat.with_fallbacks("scripted-2", "scripted-3")

    chat.ask_later("Hello")
    response = chat.generate

    response.content.should eq("second fallback")
    ChatFallbacksSpec.models(calls).should eq(%w[scripted-1 scripted-2 scripted-3])
  end

  it "skips a fallback it cannot use and tries the next one" do
    ChatSpec.script(CrystalLLM::ServerError.new("first down"),
      ChatFallbacksSpec.reply("second answer", "scripted-3"))
    chat = ChatSpec.scripted_chat.with_fallbacks("missing-model", "scripted-3")

    chat.ask("Hello").content.should eq("second answer")
  end

  it "reports a deprecated fallback given as a Model" do
    calls = ChatSpec.script(CrystalLLM::RateLimitError.new("primary rate limited"), ChatFallbacksSpec.reply("unused"))
    retiring = ChatFallbacksSpec.model("retiring-fallback-model", metadata: {shutdown_date: "2999-01-01"})
    chat = ChatSpec.scripted_chat.with_fallbacks(retiring)
    CrystalLLM.config.model_deprecation_behavior = :raise

    chat.ask_later("Hello")

    expect_raises(CrystalLLM::DeprecationError, /retiring-fallback-model is deprecated/) { chat.generate }
    ChatFallbacksSpec.models(calls).should eq(["scripted-1"])
  end

  it "skips a fallback it cannot ask to think and tries the next one" do
    calls = ChatSpec.script(CrystalLLM::ServerError.new("first down"),
      ChatFallbacksSpec.reply("second answer", "scripted-3"))
    toggle = [{type: "toggle"}]
    CrystalLLM.config.model_registry_store = ChatSpec::RegistryStore.new([
      ChatFallbacksSpec.model("scripted-1", reasoning_options: toggle), ChatFallbacksSpec.model("scripted-2"),
      ChatFallbacksSpec.model("scripted-3", reasoning_options: toggle),
    ])
    CrystalLLM::Models.reset!
    chat = ChatSpec.scripted_chat.with_thinking.with_fallbacks("scripted-2", "scripted-3")

    chat.ask("Hello").content.should eq("second answer")
    chat.model.id.should eq("scripted-1")
    ChatFallbacksSpec.models(calls).should eq(%w[scripted-1 scripted-3])
  end

  it "raises the provider error when no fallback is usable" do
    calls = ChatSpec.script(CrystalLLM::ServerError.new("first down"))
    CrystalLLM::Provider.register(:openai, CrystalLLM::Providers::OpenAI)
    chat = ChatSpec.scripted_chat.with_fallbacks(CrystalLLM::Fallback.new(id: "gpt-4o", provider: :openai))

    expect_raises(CrystalLLM::ServerError, "first down") { chat.ask("Hello") }
    chat.model.id.should eq("scripted-1")
    calls.size.should eq(1)
  end

  it "does not fallback on non-transient errors" do
    calls = ChatSpec.script(CrystalLLM::BadRequestError.new("bad request"), ChatFallbacksSpec.reply("unused"))
    chat = ChatSpec.scripted_chat.with_fallbacks("scripted-2")

    chat.ask_later("Hello")

    expect_raises(CrystalLLM::BadRequestError) { chat.generate }
    ChatFallbacksSpec.models(calls).should eq(["scripted-1"])
  end

  it "falls back on configured errors" do
    ChatSpec.script(CrystalLLM::BadRequestError.new("bad request"), ChatFallbacksSpec.reply("ok"))
    chat = ChatSpec.scripted_chat.with_fallbacks("scripted-2", on: CrystalLLM::BadRequestError)

    chat.ask_later("Hello")
    response = chat.generate

    response.content.should eq("ok")
    chat.fallback_errors.should eq([CrystalLLM::BadRequestError])
  end

  it "does not fall back when the chat is cancelled" do
    calls = ChatSpec.script(
      ChatFallbacksSpec.streaming("primary partial", "scripted-1") { ChatFallbacksSpec.reply("primary partial", "scripted-1") },
      ChatFallbacksSpec.reply("from fallback", "scripted-2"))
    chat = ChatSpec.scripted_chat.with_fallbacks("scripted-2", on: Exception)

    replies = [] of CrystalLLM::Message
    chat.after_message { |message| replies << message }
    chat.ask_later("Hello")

    expect_raises(CrystalLLM::CancelledError) { chat.generate { chat.cancel } }
    ChatFallbacksSpec.models(calls).should eq(["scripted-1"])
    chat.messages.select(&.cancelled?).map(&.content).should eq(["primary partial"])
    replies.map(&.content).should eq(["primary partial"])
  end

  it "does not fall back when the streaming block raises" do
    calls = ChatSpec.script(
      ChatFallbacksSpec.streaming("partial", "scripted-1") { ChatFallbacksSpec.reply("partial", "scripted-1") },
      ChatFallbacksSpec.reply("from fallback", "scripted-2"))
    chat = ChatSpec.scripted_chat.with_fallbacks("scripted-2", on: Exception)
    chunks = [] of String?

    chat.ask_later("Hello")

    expect_raises(IO::TimeoutError, "the page went away") do
      chat.generate do |chunk|
        chunks << chunk.content
        raise IO::TimeoutError.new("the page went away")
      end
    end
    chunks.should eq(["partial"])
    ChatFallbacksSpec.models(calls).should eq(["scripted-1"])
  end

  it "does not fall back when a message callback raises" do
    calls = ChatSpec.script(ChatFallbacksSpec.reply("answer", "scripted-1"), ChatFallbacksSpec.reply("unused"))
    chat = ChatSpec.scripted_chat.with_fallbacks("scripted-2")
    chat.after_message { |message| raise CrystalLLM::RateLimitError.new("audit") if message.role == "assistant" }

    expect_raises(CrystalLLM::RateLimitError, "audit") { chat.ask("Hello") }
    chat.messages.map(&.content).should eq(%w[Hello answer])
    ChatFallbacksSpec.models(calls).should eq(["scripted-1"])
  end

  it "reports a fallback as succeeded when after_message raises on its reply" do
    calls = ChatSpec.script(CrystalLLM::ServerError.new("down"),
      ChatFallbacksSpec.reply("fallback answer", "scripted-2"), ChatFallbacksSpec.reply("unused"))
    chat = ChatSpec.scripted_chat.with_fallbacks("scripted-2", "scripted-3")
    after_events = [] of CrystalLLM::Fallback
    chat.after_message { |message| raise CrystalLLM::RateLimitError.new("audit") if message.role == "assistant" }
    chat.after_fallback { |event| after_events << event }

    expect_raises(CrystalLLM::RateLimitError, "audit") { chat.ask("Hello") }
    chat.messages.map(&.content).should eq(["Hello", "fallback answer"])
    after_events.size.should eq(1)
    after_events.first.succeeded?.should be_true
    after_events.first.failed?.should be_false
    after_events.first.response.try(&.content).should eq("fallback answer")
    after_events.first.fallback_error.should be_nil
    ChatFallbacksSpec.models(calls).should eq(%w[scripted-1 scripted-2])
  end

  it "reports a failed fallback as failed after an earlier request succeeded" do
    ChatSpec.script(ChatFallbacksSpec.reply("first answer", "scripted-1"), CrystalLLM::ServerError.new("down"),
      CrystalLLM::ServerError.new("also down"))
    chat = ChatSpec.scripted_chat.with_fallbacks("scripted-2")
    after_events = [] of CrystalLLM::Fallback
    chat.after_fallback { |event| after_events << event }

    chat.ask("Hello")
    expect_raises(CrystalLLM::ServerError, "also down") { chat.ask("Again") }
    after_events.size.should eq(1)
    after_events.first.failed?.should be_true
    after_events.first.response.should be_nil
  end

  it "keeps a recorded fallback reply when a subscriber raises after it" do
    calls = ChatSpec.script(CrystalLLM::ServerError.new("down"),
      ChatFallbacksSpec.reply("fallback answer", "scripted-2"), ChatFallbacksSpec.reply("second answer", "scripted-3"))
    chat = ChatSpec.scripted_chat.with_fallbacks("scripted-2", "scripted-3")
    after_events = [] of CrystalLLM::Fallback
    chat.after_fallback { |event| after_events << event }
    ChatFallbacksSpec.raise_after_reply(CrystalLLM::RateLimitError.new("subscriber"))

    expect_raises(CrystalLLM::RateLimitError, "subscriber") { chat.ask("Hello") }
    chat.messages.map(&.content).should eq(["Hello", "fallback answer"])
    after_events.map(&.response.try(&.content)).should eq(["fallback answer"])
    after_events.first.succeeded?.should be_true
    ChatFallbacksSpec.models(calls).should eq(%w[scripted-1 scripted-2])
  end

  it "does not fall back when a subscriber raises after the primary model replied" do
    calls = ChatSpec.script(ChatFallbacksSpec.reply("answer", "scripted-1"),
      ChatFallbacksSpec.reply("second answer", "scripted-2"))
    chat = ChatSpec.scripted_chat.with_fallbacks("scripted-2")
    ChatFallbacksSpec.raise_after_reply(CrystalLLM::RateLimitError.new("subscriber"))

    expect_raises(CrystalLLM::RateLimitError, "subscriber") { chat.ask("Hello") }
    chat.messages.map(&.content).should eq(%w[Hello answer])
    ChatFallbacksSpec.models(calls).should eq(["scripted-1"])
  end

  it "does not retry without a parameter when a subscriber raises after the reply" do
    calls = ChatSpec.script(ChatFallbacksSpec.reply("answer", "scripted-1"), ChatFallbacksSpec.reply("unused"))
    chat = ChatSpec.scripted_chat.with_temperature(0.2).with_fallbacks(drop_unsupported: true)
    ChatFallbacksSpec.raise_after_reply(
      CrystalLLM::UnsupportedParameterError.new("subscriber", parameter: "temperature"))

    expect_raises(CrystalLLM::UnsupportedParameterError, "subscriber") { chat.ask("Hello") }
    chat.messages.map(&.content).should eq(%w[Hello answer])
    calls.size.should eq(1)
  end

  it "forgets a recorded reply once the request ends with an error" do
    ChatSpec.script(ChatFallbacksSpec.reply("answer", "scripted-1"))
    chat = ChatSpec.scripted_chat.with_fallbacks(drop_unsupported: true)
    ChatFallbacksSpec.raise_after_reply(CrystalLLM::RateLimitError.new("subscriber"))

    expect_raises(CrystalLLM::RateLimitError, "subscriber") { chat.ask("Hello") }
    chat.@generated_response.should be_nil
  end

  it "falls back after a reply recorded before fallbacks were configured" do
    ChatSpec.script(ChatFallbacksSpec.reply("first answer", "scripted-1"), CrystalLLM::ServerError.new("down"),
      ChatFallbacksSpec.reply("fallback answer", "scripted-2"))
    chat = ChatSpec.scripted_chat

    chat.ask("Hello")
    chat.with_fallbacks("scripted-2")

    chat.ask("Again").content.should eq("fallback answer")
  end

  it "reports a fallback once and does not fall back again when after_fallback raises" do
    calls = ChatSpec.script(CrystalLLM::ServerError.new("down"), ChatFallbacksSpec.reply("answer", "scripted-2"),
      ChatFallbacksSpec.reply("unused"))
    chat = ChatSpec.scripted_chat.with_fallbacks("scripted-2", "scripted-3")
    reported = [] of String?
    chat.after_fallback do |fallback|
      reported << fallback.id
      raise CrystalLLM::RateLimitError.new("audit")
    end

    expect_raises(CrystalLLM::RateLimitError, "audit") { chat.ask("Hello") }
    reported.should eq(["scripted-2"])
    ChatFallbacksSpec.models(calls).should eq(%w[scripted-1 scripted-2])
  end

  it "leaves the retries of requests made in callbacks and streaming blocks as configured" do
    ready = -> { !CrystalLLM::Transport::Connection::FALLBACK.get.nil? }
    in_request = [] of Bool
    in_application = [] of Bool
    ChatSpec.script(ChatFallbacksSpec.streaming("answer", "scripted-1") do
      in_request << ready.call
      ChatFallbacksSpec.reply("answer", "scripted-1")
    end)
    chat = ChatSpec.scripted_chat.with_fallbacks("scripted-2")
    chat.before_message { in_application << ready.call }.after_message { |_message| in_application << ready.call }

    chat.ask("Hello") { in_application << ready.call }

    # ask runs both callbacks for the question too.
    in_application.uniq.should eq([false])
    in_request.should eq([true])
  end

  it "does not fall back on an error its run reports as an interruption" do
    calls = ChatSpec.script(ChatFallbacksSpec::ClaimLost.new, ChatFallbacksSpec.reply("from fallback"))
    chat = ChatSpec.scripted_chat.with_fallbacks("scripted-2", on: Exception)
    chat.run = ChatFallbacksSpec::ClaimRun.new

    chat.ask_later("Hello")

    expect_raises(ChatFallbacksSpec::ClaimLost) { chat.generate }
    ChatFallbacksSpec.models(calls).should eq(["scripted-1"])
  end

  it "runs fallback callbacks before retrying" do
    ChatSpec.script(CrystalLLM::ServerError.new("primary failed"), ChatFallbacksSpec.reply("ok"))
    chat = ChatSpec.scripted_chat.with_fallbacks(CrystalLLM::Models.find("scripted-2"))
    before_events = [] of CrystalLLM::Fallback
    after_events = [] of CrystalLLM::Fallback
    chat.before_fallback { |event| before_events << event }
      .after_fallback { |event| after_events << event }

    chat.ask_later("Hello")
    chat.generate

    before_events.size.should eq(1)
    before_events.first.should be_a(CrystalLLM::Fallback)
    before_events.first.error.should be_a(CrystalLLM::ServerError)
    before_events.first.from.try(&.id).should eq("scripted-1")
    before_events.first.to.try(&.id).should eq("scripted-2")
    before_events.first.to.try(&.provider).should eq("scripted")
    before_events.first.attempt.should eq(1)
    before_events.first.streaming?.should be_false
    before_events.first.chunks_yielded?.should be_false

    after_events.size.should eq(1)
    after_events.first.response.try(&.content).should eq("ok")
    after_events.first.succeeded?.should be_true
    after_events.first.failed?.should be_false
  end

  it "runs fallback callbacks when the attempt fails with a non-fallback error" do
    ChatSpec.script(CrystalLLM::ServerError.new("primary failed"), CrystalLLM::BadRequestError.new("bad request"))
    chat = ChatSpec.scripted_chat.with_fallbacks("scripted-2")
    after_events = [] of CrystalLLM::Fallback
    chat.after_fallback { |event| after_events << event }

    chat.ask_later("Hello")

    expect_raises(CrystalLLM::BadRequestError) { chat.generate }
    after_events.size.should eq(1)
    after_events.first.failed?.should be_true
    after_events.first.fallback_error.should be_a(CrystalLLM::BadRequestError)
  end

  it "drops an explicit protocol override when the fallback changes provider" do
    ChatSpec.with_server(FakeLLM.error(503, "primary failed"), FakeLLM.message("ok", model: "fake-2")) do |requests|
      CrystalLLM.config.max_retries = 0
      calls = ChatSpec.script(ChatFallbacksSpec.reply("ok"))
      chat = CrystalLLM.chat(model: "fake-1", protocol: :chat).with_fallbacks("scripted-2")

      chat.ask_later("Hello")
      chat.generate

      calls.map(&.protocol).should eq([nil])

      # The chat keeps its own protocol: read back from the scripted provider,
      # which a fallback to the fake one leaves.
      calls = ChatSpec.script(CrystalLLM::ServerError.new("primary failed"), ChatFallbacksSpec.reply("again"))
      chat = CrystalLLM.chat(model: "scripted-1", protocol: :chat).with_fallbacks("fake-2")
      chat.ask_later("Hello")
      chat.generate
      chat.ask_later("Hello again")
      chat.generate

      requests.size.should eq(2)
      calls.map(&.protocol).should eq(["chat", "chat"])
    end
  end

  it "starts a new streaming message lifecycle when fallback follows yielded chunks" do
    ChatSpec.script(
      ChatFallbacksSpec.streaming("primary partial", "scripted-1") { raise CrystalLLM::ServiceUnavailableError.new("stream failed") },
      ChatFallbacksSpec.streaming("fallback chunk", "scripted-2") { ChatFallbacksSpec.reply("fallback final", "scripted-2") })
    chat = ChatSpec.scripted_chat.with_fallbacks("scripted-2")

    lifecycle = [] of Array(String)
    chunks = [] of {String, String?}
    chat.before_message { lifecycle << ["before_message", chat.model.id] }
    chat.after_message { |message| lifecycle << ["after_message", chat.model.id, message.content.to_s] }
    chat.before_fallback do |event|
      lifecycle << ["before_fallback", event.from.try(&.id).to_s, event.to.try(&.id).to_s, event.chunks_yielded?.to_s]
    end
    chat.after_fallback do |event|
      lifecycle << ["after_fallback", event.to.try(&.id).to_s, event.succeeded?.to_s]
    end

    chat.ask_later("Hello")
    response = chat.generate { |chunk| chunks << {chat.model.id, chunk.content} }

    response.content.should eq("fallback final")
    chunks.should eq([
      {"scripted-1", "primary partial"},
      {"scripted-2", "fallback chunk"},
    ])
    lifecycle.should eq([
      ["before_message", "scripted-1"],
      ["before_fallback", "scripted-1", "scripted-2", "true"],
      ["before_message", "scripted-2"],
      ["after_message", "scripted-2", "fallback final"],
      ["after_fallback", "scripted-2", "true"],
    ])
  end
end
