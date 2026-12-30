# ported from spec/ruby_llm/chat_fallback_outages_spec.rb @ ruby_llm 2.3.0.
# ruby_llm stubs OpenAI and Anthropic over HTTP; here every model is the fake
# provider's, on one local server that answers each model from its own list:
# the primary is "fake-1", the stand-in "fake-2", and the second stand-in
# "fake-3" (so a reply's provider is "fake" whichever model wrote it). A
# provider that never answers is a model whose requests the server holds.
# `request_timeout` takes whole seconds, so it is 2 where ruby_llm uses 0.5
# (1 proved too short for a loaded machine).
# Retry waits are recorded instead of slept in every example (ruby_llm
# records them in one and sleeps the short ones). Every upstream example is
# ported.

require "./spec_helper"
require "./support/chat_helpers"

module ChatFallbackOutagesSpec
  # Marks a model whose requests the server holds without answering.
  SILENT = FakeLLM::Reply.new(status: 0)

  class_getter waits = [] of Float64

  class Clock < CrystalLLM::Tool
    description "Tells the time"

    class_property on_call : Proc(Nil)? = nil

    def self.tool_name : String
      "clock"
    end

    def execute
      Clock.on_call.try(&.call)
      "noon"
    end
  end

  # Runs a server that answers each model with the next of its replies
  # (the last one again once they run out), configured as ruby_llm's
  # context is, and yields the requests it received.
  def self.with_models(replies : Hash(String, Array(FakeLLM::Reply)),
                       & : Array(TransportSpec::Request) ->) : Nil
    served = Hash(String, Int32).new(0)
    received = [] of Array(TransportSpec::Request)
    release = Channel(Nil).new
    handler = ->(context : HTTP::Server::Context, count : Int32) do
      model = JSON.parse(received.first[count - 1].body)["model"].as_s
      list = replies[model]
      reply = list[{served[model], list.size - 1}.min]
      served[model] += 1
      if reply.status == 0
        select
        when release.receive?
        when timeout(5.seconds)
        end
      else
        context.response.status_code = reply.status
        context.response.content_type = reply.content_type
        reply.headers.each { |name, value| context.response.headers[name] = value }
        context.response.print(reply.body)
      end
    end
    previous_sleeper = CrystalLLM::Transport::Retry.sleeper
    CrystalLLM::Transport::Retry.sleeper = ->(seconds : Float64) { waits << seconds; nil }
    waits.clear
    begin
      TransportSpec.with_server(handler) do |base, requests|
        received << requests
        ChatSpec.configure("#{base}/v1")
        config = CrystalLLM.config
        config.max_retries = 2
        config.retry_interval = 0.0
        config.retry_interval_randomness = 0.0
        config.retry_max_interval = 30
        yield requests
      end
    ensure
      release.close
      CrystalLLM::Transport::Retry.sleeper = previous_sleeper
    end
  end

  def self.requested(requests : Array(TransportSpec::Request), model : String) : Int32
    requests.count { |request| JSON.parse(request.body)["model"] == model }
  end

  def self.plain_chat : CrystalLLM::Chat
    CrystalLLM.chat(model: "fake-1")
  end

  def self.chat(fallbacks : Array(String) = ["fake-2"]) : CrystalLLM::Chat
    plain_chat.with_fallbacks(fallbacks)
  end

  def self.rate_limited(retry_after : String? = nil, *, headers : Hash(String, String)? = nil) : FakeLLM::Reply
    headers ||= retry_after ? {"Retry-After" => retry_after} : {} of String => String
    FakeLLM.error(429, "Rate limit reached", headers: headers)
  end

  def self.text(text : String, model : String) : FakeLLM::Reply
    FakeLLM.message(text, model: model, input: 3, output: 1)
  end

  def self.tool_call(model : String = "fake-2") : FakeLLM::Reply
    FakeLLM.message("", model: model, tool_calls: [ChatSpec.tool_call("toolu_1", "clock")], finish_reason: "tool_use")
  end

  def self.assistants(chat : CrystalLLM::Chat) : Array(CrystalLLM::Message)
    chat.messages.select { |message| message.role == "assistant" }
  end
end

describe CrystalLLM::Chat do
  before_each { ChatFallbackOutagesSpec::Clock.on_call = nil }

  describe "a provider that accepts the connection and never answers" do
    it "falls back after one timeout when a fallback is left" do
      ChatFallbackOutagesSpec.with_models({"fake-1" => [ChatFallbackOutagesSpec::SILENT],
                                           "fake-2" => [ChatFallbackOutagesSpec.text("Hi", "fake-2")]}) do |requests|
        CrystalLLM.config.request_timeout = 2

        reply = ChatFallbackOutagesSpec.chat.ask("Hi")

        reply.content.should eq("Hi")
        reply.model_id.should eq("fake-2")
        ChatFallbackOutagesSpec.requested(requests, "fake-1").should eq(1)
      end
    end

    it "still retries the same model when no fallback is left" do
      ChatFallbackOutagesSpec.with_models({"fake-1" => [ChatFallbackOutagesSpec::SILENT]}) do |requests|
        CrystalLLM.config.request_timeout = 2

        expect_raises(CrystalLLM::ConnectionError) { ChatFallbackOutagesSpec.plain_chat.ask("Hi") }
        ChatFallbackOutagesSpec.requested(requests, "fake-1").should eq(3)
      end
    end
  end

  describe "a rate limit" do
    it "falls back instead of waiting out a long Retry-After" do
      ChatFallbackOutagesSpec.with_models({"fake-1" => [ChatFallbackOutagesSpec.rate_limited("20")],
                                           "fake-2" => [ChatFallbackOutagesSpec.text("Hi", "fake-2")]}) do |requests|
        started = Time.instant
        reply = ChatFallbackOutagesSpec.chat.ask("Hi")

        reply.model_id.should eq("fake-2")
        ChatFallbackOutagesSpec.requested(requests, "fake-1").should eq(1)
        (Time.instant - started).should be < 5.seconds
        ChatFallbackOutagesSpec.waits.should be_empty
      end
    end

    it "falls back instead of waiting out a long hint the provider gives in its own headers" do
      limited = ChatFallbackOutagesSpec.rate_limited(headers: {"retry-after-ms" => "15000"})
      ChatFallbackOutagesSpec.with_models({"fake-1" => [limited],
                                           "fake-2" => [ChatFallbackOutagesSpec.text("Hi", "fake-2")]}) do |requests|
        ChatFallbackOutagesSpec.chat.ask("Hi").model_id.should eq("fake-2")
        ChatFallbackOutagesSpec.requested(requests, "fake-1").should eq(1)
      end
    end

    it "retries the same model when the wait is short" do
      ChatFallbackOutagesSpec.with_models({"fake-1" => [ChatFallbackOutagesSpec.rate_limited("0.1"),
                                                        ChatFallbackOutagesSpec.text("Hi", "fake-1")],
                                           "fake-2" => [ChatFallbackOutagesSpec.text("Hi", "fake-2")]}) do |requests|
        reply = ChatFallbackOutagesSpec.chat.ask("Hi")

        reply.model_id.should eq("fake-1")
        ChatFallbackOutagesSpec.requested(requests, "fake-1").should eq(2)
        ChatFallbackOutagesSpec.requested(requests, "fake-2").should eq(0)
      end
    end

    it "waits on the same model when no fallback is left, as before" do
      ChatFallbackOutagesSpec.with_models({"fake-1" => [ChatFallbackOutagesSpec.rate_limited("0.2"),
                                                        ChatFallbackOutagesSpec.text("Hi", "fake-1")]}) do |requests|
        CrystalLLM.config.max_retries = 1

        ChatFallbackOutagesSpec.plain_chat.ask("Hi").content.should eq("Hi")
        ChatFallbackOutagesSpec.requested(requests, "fake-1").should eq(2)
      end
    end

    it "retries the same model when the error would not fall back" do
      ChatFallbackOutagesSpec.with_models({"fake-1" => [ChatFallbackOutagesSpec.rate_limited("3"),
                                                        ChatFallbackOutagesSpec.text("Hi", "fake-1")],
                                           "fake-2" => [ChatFallbackOutagesSpec.text("Hi", "fake-2")]}) do |requests|
        reply = ChatFallbackOutagesSpec.plain_chat
          .with_fallbacks("fake-2", on: [CrystalLLM::ServerError] of Exception.class).ask("Hi")

        reply.model_id.should eq("fake-1")
        ChatFallbackOutagesSpec.requested(requests, "fake-1").should eq(2)
        ChatFallbackOutagesSpec.requested(requests, "fake-2").should eq(0)
      end
    end
  end

  describe "within one run" do
    it "stays on the stand-in for the tool round, and the next ask tries the chat model first" do
      ChatFallbackOutagesSpec.with_models({
        "fake-1" => [ChatFallbackOutagesSpec.rate_limited("20")],
        "fake-2" => [ChatFallbackOutagesSpec.tool_call, ChatFallbackOutagesSpec.text("It is noon", "fake-2"),
                     ChatFallbackOutagesSpec.text("Still noon", "fake-2")],
      }) do |requests|
        conversation = ChatFallbackOutagesSpec.chat.with_tools(ChatFallbackOutagesSpec::Clock)
        fallbacks = [] of {String?, String?}
        conversation.before_fallback { |fallback| fallbacks << {fallback.from.try(&.id), fallback.to.try(&.id)} }

        reply = conversation.ask("What time is it?")

        reply.content.should eq("It is noon")
        reply.model_id.should eq("fake-2")
        reply.provider.should eq("fake")
        ChatFallbackOutagesSpec.assistants(conversation).map(&.provider).should eq(%w[fake fake])
        ChatFallbackOutagesSpec.assistants(conversation).all?(&.stood_in?).should be_true
        ChatFallbackOutagesSpec.requested(requests, "fake-1").should eq(1)
        ChatFallbackOutagesSpec.requested(requests, "fake-2").should eq(2)
        fallbacks.should eq([{"fake-1", "fake-2"}])
        conversation.model.id.should eq("fake-1")

        conversation.ask("And now?")

        ChatFallbackOutagesSpec.requested(requests, "fake-1").should eq(2)
        fallbacks.should eq([{"fake-1", "fake-2"}] * 2)
      end
    end

    it "moves on from a stand-in that fails later in the run, without going back" do
      ChatFallbackOutagesSpec.with_models({
        "fake-1" => [ChatFallbackOutagesSpec.rate_limited("20")],
        "fake-2" => [ChatFallbackOutagesSpec.tool_call, ChatFallbackOutagesSpec.rate_limited("20")],
        "fake-3" => [ChatFallbackOutagesSpec.text("It is noon", "fake-3")],
      }) do |requests|
        reply = ChatFallbackOutagesSpec.chat(["fake-2", "fake-3"]).with_tools(ChatFallbackOutagesSpec::Clock)
          .ask("What time is it?")

        reply.content.should eq("It is noon")
        ChatFallbackOutagesSpec.requested(requests, "fake-1").should eq(1)
        ChatFallbackOutagesSpec.requested(requests, "fake-2").should eq(2)
        ChatFallbackOutagesSpec.requested(requests, "fake-3").should eq(1)
      end
    end

    it "starts on the chat model again once the fallbacks change during the run" do
      ChatFallbackOutagesSpec.with_models({
        "fake-1" => [ChatFallbackOutagesSpec.rate_limited("20")],
        "fake-2" => [ChatFallbackOutagesSpec.tool_call, ChatFallbackOutagesSpec.text("It is noon", "fake-2")],
      }) do |requests|
        conversation = ChatFallbackOutagesSpec.chat
        ChatFallbackOutagesSpec::Clock.on_call = -> { conversation.with_fallbacks("fake-2"); nil }
        conversation.with_tools(ChatFallbackOutagesSpec::Clock)

        conversation.ask("What time is it?").content.should eq("It is noon")
        ChatFallbackOutagesSpec.requested(requests, "fake-1").should eq(2)
      end
    end

    it "treats each generate called directly as a run of its own" do
      ChatFallbackOutagesSpec.with_models({"fake-1" => [ChatFallbackOutagesSpec.rate_limited("20")],
                                           "fake-2" => [ChatFallbackOutagesSpec.text("Hi", "fake-2")]}) do |requests|
        conversation = ChatFallbackOutagesSpec.chat

        2.times { conversation.ask_later("Hi").generate }

        ChatFallbackOutagesSpec.requested(requests, "fake-1").should eq(2)
        ChatFallbackOutagesSpec.assistants(conversation).all?(&.stood_in?).should be_true
      end
    end

    it "still retries the last fallback as configured" do
      ChatFallbackOutagesSpec.with_models({"fake-1" => [ChatFallbackOutagesSpec.rate_limited("20")],
                                           "fake-2" => [ChatFallbackOutagesSpec.rate_limited("20"),
                                                        ChatFallbackOutagesSpec.text("Hi", "fake-2")]}) do |requests|
        ChatFallbackOutagesSpec.chat.ask("Hi").content.should eq("Hi")
        ChatFallbackOutagesSpec.requested(requests, "fake-2").should eq(2)
        ChatFallbackOutagesSpec.waits.should eq([20.0])
      end
    end
  end
end
