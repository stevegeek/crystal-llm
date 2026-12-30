# ported from spec/ruby_llm/chat_fallback_retry_info_spec.rb @ ruby_llm 2.3.0.
# ruby_llm falls back from Vertex AI to Gemini, whose protocol reads the
# RetryInfo of a rate limit (`Protocols::Gemini::RetryInfo#retry_delay`).
# Other providers are not depended on here, so the chat model is "hint-1" of
# a provider on the fake wire format whose `retry_delay` reads RetryInfo as
# Gemini's does, and the fallback is "fake-2", both on one local server that
# answers each model from its own list. Retry waits are recorded instead of
# slept, as upstream. Every upstream example is ported.

require "./spec_helper"
require "./support/chat_helpers"

module ChatFallbackRetryInfoSpec
  class_getter waits = [] of Float64

  class Hinting < CrystalLLM::Provider
    protocol :chat, FakeLLM::Chat

    DURATION = /\A\d+(\.\d+)?s\z/

    def api_base : String
      @config.fake_api_base.not_nil!
    end

    def headers : Hash(String, String)
      {} of String => String
    end

    def retry_delay(response : CrystalLLM::Transport::Response) : Float64?
      body = response.body
      text = body.as_s?
      body = (JSON.parse(text) rescue body) if text
      parts = body.as_a? || [body]
      errors = parts.compact_map { |part| part.as_h?.try(&.["error"]?).try(&.as_h?) }
      details = errors.flat_map { |error| error["details"]?.try(&.as_a?) || [] of JSON::Any }
      details.compact_map do |detail|
        delay = detail.as_h?.try(&.["retryDelay"]?).try(&.as_s?)
        delay.rchop("s").to_f if delay && delay.matches?(DURATION)
      end.max?
    end
  end

  def self.error_body(delay : String) : String
    {error: {code: 429, message: "Resource exhausted", status: "RESOURCE_EXHAUSTED",
             details: [{"@type": "type.googleapis.com/google.rpc.RetryInfo", retryDelay: delay}]}}.to_json
  end

  def self.rate_limited(delay : String) : FakeLLM::Reply
    FakeLLM.json(error_body(delay), status: 429)
  end

  def self.reply(text : String, model : String = "hint-1") : FakeLLM::Reply
    FakeLLM.chunks(text, model: model)
  end

  def self.json_reply(text : String, model : String = "hint-1") : FakeLLM::Reply
    FakeLLM.message(text, model: model)
  end

  # Runs a server that answers each model with the next of its replies
  # (the last one again once they run out), and yields the requests.
  def self.with_models(replies : Hash(String, Array(FakeLLM::Reply)),
                       & : Array(TransportSpec::Request) ->) : Nil
    served = Hash(String, Int32).new(0)
    received = [] of Array(TransportSpec::Request)
    handler = ->(context : HTTP::Server::Context, count : Int32) do
      model = JSON.parse(received.first[count - 1].body)["model"].as_s
      list = replies[model]
      reply = list[{served[model], list.size - 1}.min]
      served[model] += 1
      context.response.status_code = reply.status
      context.response.content_type = reply.content_type
      context.response.print(reply.body)
    end
    previous_sleeper = CrystalLLM::Transport::Retry.sleeper
    CrystalLLM::Transport::Retry.sleeper = ->(seconds : Float64) { waits << seconds; nil }
    waits.clear
    begin
      TransportSpec.with_server(handler) do |base, requests|
        received << requests
        ChatSpec.configure("#{base}/v1")
        CrystalLLM::Provider.register(:hinting, Hinting)
        hint = CrystalLLM::Model.new(FakeLLM.model("hint-1").to_h.merge({"provider" => JSON::Any.new("hinting")}))
        config = CrystalLLM.config
        config.model_registry_store = ChatSpec::RegistryStore.new(ChatSpec::MODELS.map { |id| FakeLLM.model(id) } + [hint])
        CrystalLLM::Models.reset!
        config.max_retries = 3
        config.retry_interval = 0.0
        config.retry_interval_randomness = 0.0
        config.retry_max_interval = 30
        yield requests
      end
    ensure
      CrystalLLM::Transport::Retry.sleeper = previous_sleeper
    end
  end

  def self.requested(requests : Array(TransportSpec::Request), model : String) : Int32
    requests.count { |request| JSON.parse(request.body)["model"] == model }
  end

  def self.chat : CrystalLLM::Chat
    CrystalLLM.chat(model: "hint-1").with_fallbacks("fake-2")
  end
end

describe CrystalLLM::Chat do
  it "waits as asked when a stream reports the rate limit after answering 200" do
    stream_error = FakeLLM.stream(ChatFallbackRetryInfoSpec.error_body("1.5s"), done: false)
    ChatFallbackRetryInfoSpec.with_models({"hint-1" => [stream_error, ChatFallbackRetryInfoSpec.reply("waited")],
                                           "fake-2" => [FakeLLM.message("stood in", model: "fake-2")]}) do |requests|
      ChatFallbackRetryInfoSpec.chat.ask("Hi") { |_chunk| nil }.content.should eq("waited")
      ChatFallbackRetryInfoSpec.requested(requests, "hint-1").should eq(2)
      ChatFallbackRetryInfoSpec.waits.should eq([1.5])
    end
  end

  {
    "a streaming request"            => {true, false},
    "a request that does not stream" => {false, true},
  }.each do |path, (streaming, json)|
    ask = ->(conversation : CrystalLLM::Chat) do
      streaming ? conversation.ask("Hi") { |_chunk| nil } : conversation.ask("Hi")
    end
    answer = ->(text : String, model : String) do
      json ? ChatFallbackRetryInfoSpec.json_reply(text, model) : ChatFallbackRetryInfoSpec.reply(text, model)
    end

    describe "RetryInfo on #{path}" do
      it "goes to the fallback at once on a long hint" do
        ChatFallbackRetryInfoSpec.with_models({"hint-1" => [ChatFallbackRetryInfoSpec.rate_limited("30s")],
                                               "fake-2" => [answer.call("stood in", "fake-2")]}) do |requests|
          ask.call(ChatFallbackRetryInfoSpec.chat).content.should eq("stood in")
          ChatFallbackRetryInfoSpec.requested(requests, "hint-1").should eq(1)
          ChatFallbackRetryInfoSpec.requested(requests, "fake-2").should eq(1)
          ChatFallbackRetryInfoSpec.waits.should be_empty
        end
      end

      it "retries on the same model on a short hint" do
        ChatFallbackRetryInfoSpec.with_models({"hint-1" => [ChatFallbackRetryInfoSpec.rate_limited("1.5s"),
                                                            answer.call("waited", "hint-1")],
                                               "fake-2" => [answer.call("stood in", "fake-2")]}) do |requests|
          ask.call(ChatFallbackRetryInfoSpec.chat).content.should eq("waited")
          ChatFallbackRetryInfoSpec.requested(requests, "hint-1").should eq(2)
          ChatFallbackRetryInfoSpec.requested(requests, "fake-2").should eq(0)
          ChatFallbackRetryInfoSpec.waits.should eq([1.5])
        end
      end

      it "retries at the two second bound" do
        ChatFallbackRetryInfoSpec.with_models({"hint-1" => [ChatFallbackRetryInfoSpec.rate_limited("2s"),
                                                            answer.call("waited", "hint-1")],
                                               "fake-2" => [answer.call("stood in", "fake-2")]}) do |requests|
          ask.call(ChatFallbackRetryInfoSpec.chat).content.should eq("waited")
          ChatFallbackRetryInfoSpec.requested(requests, "hint-1").should eq(2)
          ChatFallbackRetryInfoSpec.waits.should eq([2.0])
        end
      end

      it "retries with its usual backoff on a malformed hint" do
        ChatFallbackRetryInfoSpec.with_models({"hint-1" => [ChatFallbackRetryInfoSpec.rate_limited("soon"),
                                                            answer.call("waited", "hint-1")],
                                               "fake-2" => [answer.call("stood in", "fake-2")]}) do |requests|
          ask.call(ChatFallbackRetryInfoSpec.chat).content.should eq("waited")
          ChatFallbackRetryInfoSpec.requested(requests, "hint-1").should eq(2)
        end
      end
    end
  end
end
