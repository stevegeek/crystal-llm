# ported from spec/ruby_llm/protocol/streaming_failures_spec.rb @ ruby_llm 2.3.0.

require "../spec_helper"
require "../support/fake_provider"
require "./streaming_support"

private class StreamingSpecHookError < Exception
end

# Chats with the shipped providers against a server that answers with
# server-sent events.
private module StreamEndSpec
  TEXT = %({"choices": [{"delta": {"content": "Hel"}}]})

  # Streams the events listed under the first path the request's starts with.
  def self.with_streams(streams : Hash(String, Array(String)), & : ->) : Nil
    handler = ->(context : HTTP::Server::Context, _count : Int32) do
      _, events = streams.find! { |path, _| context.request.path.starts_with?(path) }
      context.response.content_type = "text/event-stream"
      events.each { |event| context.response << "data: " << event << "\n\n" }
    end
    TransportSpec.with_server(handler) do |base, _requests|
      CrystalLLM::Provider.register(:openai, CrystalLLM::Providers::OpenAI)
      CrystalLLM::Provider.register(:anthropic, CrystalLLM::Providers::Anthropic)
      CrystalLLM::Provider.register(:gemini, CrystalLLM::Providers::Gemini)
      CrystalLLM::Provider.register(:cohere, CrystalLLM::Providers::Cohere)
      {% for provider in %w[openai anthropic gemini cohere] %}
        CrystalLLM.config.{{ provider.id }}_api_key = "test"
        CrystalLLM.config.{{ provider.id }}_api_base = "#{base}/v1"
      {% end %}
      CrystalLLM.config.max_retries = 0
      yield
    end
  end

  def self.model(provider : String) : CrystalLLM::Model
    CrystalLLM::Model.default("stream-end-1", provider)
  end

  def self.chat(provider : String, protocol : String? = nil) : CrystalLLM::Chat
    CrystalLLM::Chat.new(model: "stream-end-1", provider: provider, protocol: protocol, assume_model_exists: true)
  end
end

private def one_chunk : FakeLLM::Reply
  FakeLLM.stream({model: "fake-1", content: "hi"}, done: false)
end

describe CrystalLLM::Protocol::Streaming do
  before_each { FakeLLM.register }

  it "raises for a 200 with a plain JSON body instead of returning a blank answer" do
    FakeLLM.with_server(FakeLLM.json({id: "x", output: [] of String})) do |provider, _requests|
      expect_raises(CrystalLLM::Error, "Provider returned no stream events") do
        StreamingSpec.complete(provider) { |_chunk| raise "No chunks should be delivered" }
      end
    end
  end

  it "raises for a 200 with an empty body" do
    FakeLLM.with_server(FakeLLM::Reply.new(body: "")) do |provider, _requests|
      expect_raises(CrystalLLM::Error, "Provider returned no stream events") { StreamingSpec.complete(provider) }
    end
  end

  {
    401 => CrystalLLM::UnauthorizedError, 403 => CrystalLLM::ForbiddenError,
    429 => CrystalLLM::RateLimitError, 503 => CrystalLLM::ServiceUnavailableError,
  }.each do |status, error_class|
    it "reports a #{status} with its own class and the provider's message" do
      FakeLLM.with_server(FakeLLM.error(status, "From the provider")) do |provider, _requests|
        delivered = 0

        error = expect_raises(CrystalLLM::Error) { StreamingSpec.complete(provider) { |_chunk| delivered += 1 } }

        error.class.should eq(error_class)
        error.provider_message.should eq("From the provider")
        error.response.not_nil!.status.should eq(status)
        error.request_protocol.should be_a(FakeLLM::Chat)
        delivered.should eq(0)
      end
    end
  end

  it "reports a failure whose body arrives in several reads" do
    body = FakeLLM.error(429, "From the provider").body
    scripts = [StreamingSpec::Script.new([body[0, 12], body[12, 9], body[21..]], status: 429,
      content_type: "application/json")]
    StreamingSpec.with_scripted_server(scripts, max_retries: 0) do |provider, _count|
      error = expect_raises(CrystalLLM::RateLimitError) { StreamingSpec.complete(provider) }

      error.provider_message.should eq("From the provider")
    end
  end

  it "keeps the class and message of a failure body that is not JSON" do
    reply = FakeLLM::Reply.new(status: 400, body: "maximum context length exceeded", content_type: "text/plain")
    FakeLLM.with_server(reply) do |provider, _requests|
      error = expect_raises(CrystalLLM::ContextLengthExceededError) { StreamingSpec.complete(provider) }

      error.provider_message.should eq("maximum context length exceeded")
      error.response.not_nil!.status.should eq(400)
    end
  end

  it "reports a failure that has no body by its status" do
    FakeLLM.with_server(FakeLLM::Reply.new(status: 503, body: "")) do |provider, requests|
      expect_raises(CrystalLLM::ServiceUnavailableError) { StreamingSpec.complete(provider) }
      requests.size.should eq(2)
    end
  end

  it "raises an error body sent with a 200" do
    reply = FakeLLM.json({error: {message: "In the body", status: 500}})
    FakeLLM.with_server(reply) do |provider, _requests|
      expect_raises(CrystalLLM::ServerError, /In the body/) { StreamingSpec.complete(provider) }
    end
  end

  it "raises an error body sent with a 200 in several reads" do
    body = %({"error":{"message":"In the body","status":403}})
    scripts = [StreamingSpec::Script.new(["\n", body[0, 10], body[10, 20], body[30..]],
      content_type: "application/json")]
    StreamingSpec.with_scripted_server(scripts) do |provider, _count|
      error = expect_raises(CrystalLLM::ForbiddenError, /In the body/) { StreamingSpec.complete(provider) }

      error.response.not_nil!.status.should eq(403)
    end
  end

  it "raises rather than keep a JSON body sent with a 200 that is too large to read" do
    reply = FakeLLM.json(%({"detail":"#{"x" * StreamingSpec::LIMIT}"}))
    FakeLLM.with_server(reply) do |provider, _requests|
      expect_raises(CrystalLLM::Error, "Streaming JSON response exceeds #{StreamingSpec::LIMIT} bytes") do
        StreamingSpec.complete(provider)
      end
    end
  end

  it "raises the error a data event carries" do
    reply = FakeLLM.stream({error: {message: "Slow down", status: 429}})
    FakeLLM.with_server(reply) do |provider, requests|
      error = expect_raises(CrystalLLM::RateLimitError, /Slow down/) do
        StreamingSpec.complete(provider) { |_chunk| raise "No chunks should be delivered" }
      end

      error.provider_message.should eq("Slow down")
      error.response.not_nil!.body["error"]["status"].should eq(429)
      requests.size.should eq(2)
    end
  end

  it "raises the error an error event carries" do
    reply = FakeLLM::Reply.new(body: %(event: error\ndata: {"error":{"message":"Overloaded","status":529}}\n\n),
      content_type: "text/event-stream")
    FakeLLM.with_server(reply) do |provider, _requests|
      expect_raises(CrystalLLM::OverloadedError, /Overloaded/) { StreamingSpec.complete(provider) }
    end
  end

  describe "an error from the caller's block" do
    it "passes through as it is" do
      FakeLLM.with_server(one_chunk) do |provider, requests|
        expect_raises(StreamingSpecHookError, "unfinished hook") do
          StreamingSpec.complete(provider) { |_chunk| raise StreamingSpecHookError.new("unfinished hook") }
        end
        requests.size.should eq(1)
      end
    end

    it "passes through when it is a NotImplementedError" do
      FakeLLM.with_server(one_chunk) do |provider, _requests|
        expect_raises(NotImplementedError, /unfinished hook/) do
          StreamingSpec.complete(provider) { |_chunk| raise NotImplementedError.new("unfinished hook") }
        end
      end
    end

    it "passes through when it is a network error of the caller's own" do
      FakeLLM.with_server(one_chunk) do |provider, requests|
        raised = IO::TimeoutError.new("my own request")

        error = expect_raises(IO::TimeoutError, "my own request") do
          StreamingSpec.complete(provider) { |_chunk| raise raised }
        end

        error.should be(raised)
        requests.size.should eq(1)
      end
    end

    it "is not claimed as this request's error, nor retried, when it is the error of another request" do
      FakeLLM.with_server(one_chunk) do |provider, requests|
        raised = CrystalLLM::RateLimitError.new("another request", response: http_response(429))

        error = expect_raises(CrystalLLM::RateLimitError, "another request") do
          StreamingSpec.complete(provider) { |_chunk| raise raised }
        end

        error.should be(raised)
        error.request_protocol.should be_nil
        error.request_payload.should be_nil
        requests.size.should eq(1)
        TransportSpec.delays.should be_empty
      end
    end

    it "fails the attempt in the usage it records" do
      FakeLLM.with_server(one_chunk) do |provider, _requests|
        recorded = [] of CrystalLLM::Accounting::Usage::Entry
        recorder = ->(entry : CrystalLLM::Accounting::Usage::Entry) { recorded << entry; nil }

        expect_raises(StreamingSpecHookError) do
          StreamingSpec.complete(provider, usage_recorder: recorder) do |_chunk|
            raise StreamingSpecHookError.new("unfinished hook")
          end
        end

        recorded.map(&.status).should eq(["failed"])
      end
    end
  end

  describe "a stream that closes before its answer ends" do
    {
      {"openai", "chat_completions"} => %({"choices": [{"delta": {"content": "Hel"}}]}),
      {"openai", "responses"}        => %({"type": "response.output_text.delta", "output_index": 0, "content_index": 0, "delta": "Hel"}),
      {"anthropic", nil}             => %({"type": "content_block_delta", "index": 0, "delta": {"type": "text_delta", "text": "Hel"}}),
      {"gemini", nil}                => %({"candidates": [{"content": {"parts": [{"text": "Hel"}]}}]}),
      {"cohere", nil}                => %({"type": "content-delta", "index": 0, "delta": {"message": {"content": {"text": "Hel"}}}}),
    }.each do |(provider, protocol), event|
      it "raises on #{[provider, protocol].compact.join(" ")} after delivering the text so far" do
        StreamEndSpec.with_streams({"/" => [event]}) do
          chunks = [] of String?

          expect_raises(CrystalLLM::ConnectionError, "Provider stream ended before completion") do
            StreamEndSpec.chat(provider, protocol).ask("Hi") { |chunk| chunks << chunk.content }
          end
          chunks.should eq(["Hel"])
        end
      end
    end

    it "takes [DONE] or a finish reason as the end of a Chat Completions answer" do
      ["[DONE]", %({"choices": [{"delta": {}, "finish_reason": "stop"}]})].each do |ending|
        StreamEndSpec.with_streams({"/" => [StreamEndSpec::TEXT, ending]}) do
          StreamEndSpec.chat("openai", "chat_completions").ask("Hi") { |_chunk| nil }.content.should eq("Hel")
        end
      end
    end

    it "takes an incomplete response that names no reason as ended" do
      ended = %({"type": "response.incomplete", "response": {"status": "incomplete", "output": []}})
      StreamEndSpec.with_streams({"/" => [ended]}) do
        StreamEndSpec.chat("openai", "responses").ask("Hi") { |_chunk| nil }.should be_a(CrystalLLM::Message)
      end
    end

    it "starts a retried attempt without the [DONE] of the dropped one" do
      text = FakeLLM.stream({model: "fake-1", content: "Hel"}, done: false).body
      scripts = [StreamingSpec::Script.new(["data: [DONE]\n\n"], drop: true), StreamingSpec::Script.new([text])]
      StreamingSpec.with_scripted_server(scripts) do |provider, attempts|
        expect_raises(CrystalLLM::ConnectionError, "Provider stream ended before completion") do
          StreamingSpec.complete(provider)
        end
        attempts.call.should eq(2)
      end
    end

    it "checks each stream a reused protocol makes on its own" do
      ended = FakeLLM.stream({model: "fake-1", content: "Hello", finish: "stop"}, done: true)
      FakeLLM.with_server(ended, FakeLLM.stream({model: "fake-1", content: "Hel"}, done: false)) do |provider, _requests|
        protocol = FakeLLM::Chat.new(provider, FakeLLM.model)
        ask = -> do
          protocol.complete(StreamingSpec.messages, tools: FakeLLM.tools, temperature: nil,
            on_chunk: ->(_chunk : CrystalLLM::Chunk) { nil })
        end
        ask.call

        expect_raises(CrystalLLM::ConnectionError, "Provider stream ended before completion") { ask.call }
      end
    end

    it "falls back" do
      answer = %({"candidates": [{"content": {"parts": [{"text": "Hello"}]}, "finishReason": "STOP"}]})
      StreamEndSpec.with_streams({"/v1/chat/completions" => [StreamEndSpec::TEXT], "/" => [answer]}) do
        chat = StreamEndSpec.chat("openai", "chat_completions")
          .with_fallbacks(StreamEndSpec.model("gemini"))

        chat.ask("Hi") { |_chunk| nil }.content.should eq("Hello")
      end
    end
  end
end
