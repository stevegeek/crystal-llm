# ported from spec/ruby_llm/chat_fallbacks_spec.rb @ ruby_llm 2.2.3.
# ruby_llm stubs model resolution and each provider's `complete`; here the
# models "primary-model", "fallback-model", and "second-fallback-model" are
# "scripted-1", "scripted-2", and "scripted-3" of the scripted provider,
# whose script answers each attempt in turn, and an example that moves to
# another provider moves to the fake one ("fake-2"), on a local server. A
# fallback that cannot be used is a model the registry lacks, or one of a
# provider without its key (OpenAI). ruby_llm's `Faraday::TimeoutError` is
# an `IO::TimeoutError`. Every upstream example is ported.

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
