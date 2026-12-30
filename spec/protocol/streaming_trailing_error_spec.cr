# ported from spec/ruby_llm/protocol/streaming_trailing_error_spec.rb @ ruby_llm 2.3.0.

require "../spec_helper"
require "../support/fake_provider"
require "./streaming_support"

# An event, then a bare JSON error with a 200 status: the shape of a wire
# capture from a provider whose stream failed after it had started.
private EVENT = %(data: {"model": "fake-1","content": " Cui",) +
                %("createTime": "2026-11-06T14:49:07.662068Z","responseId": "4-jtarS0KPq86PMPhYeg-Ak"}\r\n\r\n)
private ERROR = %({\n  "error": {\n    "code": 500,\n    "message": "Internal error encountered.",\n) +
                %(    "status": "INTERNAL"\n  }\n}\n)
private FINISHED = %(data: {"content": "!","finish_reason": "stop"}\n\n)

private def stream(body : String) : FakeLLM::Reply
  FakeLLM::Reply.new(body: body, content_type: "text/event-stream")
end

private def recorder(into recorded : Array(CrystalLLM::Accounting::Usage::Entry))
  ->(entry : CrystalLLM::Accounting::Usage::Entry) { recorded << entry; nil }
end

# The protocols below, with their stream reader made callable.
module TrailingErrorSpec
  module Reading
    def spec_read_stream(body : String) : Nil
      handler = build_on_data_handler(CrystalLLM::Transport::StreamProgress.new,
        CrystalLLM::Protocol::Streaming::StreamState.new) { |_event| nil }
      handler.call(body.to_slice, body.bytesize.to_i64, StreamingSpec.env)
    end
  end

  def self.config : CrystalLLM::Configuration
    config = CrystalLLM::Configuration.new
    config.vertexai_project_id = "test"
    config.vertexai_location = "global"
    config.openai_api_key = config.anthropic_api_key = config.xai_api_key = "test"
    config.openrouter_api_key = config.mistral_api_key = "test"
    config
  end
end

class CrystalLLM::Providers::VertexAI::Gemini
  include TrailingErrorSpec::Reading
end

class CrystalLLM::Providers::OpenAI::Responses
  include TrailingErrorSpec::Reading
end

class CrystalLLM::Protocols::Anthropic
  include TrailingErrorSpec::Reading
end

class CrystalLLM::Providers::XAI::Responses
  include TrailingErrorSpec::Reading
end

class CrystalLLM::Providers::OpenRouter::ChatCompletions
  include TrailingErrorSpec::Reading
end

class CrystalLLM::Providers::Mistral::ChatCompletions
  include TrailingErrorSpec::Reading
end

describe CrystalLLM::Protocol::Streaming do
  before_each { FakeLLM.register }

  it "raises a bare JSON error that follows an event" do
    FakeLLM.with_server(stream(EVENT + ERROR)) do |provider, _requests|
      chunks = [] of String?

      error = expect_raises(CrystalLLM::ServerError, /Internal error encountered/) do
        StreamingSpec.complete(provider) { |chunk| chunks << chunk.content }
      end

      chunks.should eq([" Cui"])
      error.response.not_nil!.body["error"]["status"].should eq("INTERNAL")
      error.request_protocol.should be_a(FakeLLM::Chat)
    end
  end

  it "raises an error whose last line has no line break" do
    FakeLLM.with_server(stream(EVENT + ERROR.chomp)) do |provider, _requests|
      expect_raises(CrystalLLM::ServerError, /Internal error encountered/) { StreamingSpec.complete(provider) }
    end
  end

  it "raises the error its status maps to" do
    body = %(#{EVENT}{"error": {"status": 429, "message": "Slow down", "code": "RESOURCE_EXHAUSTED"}}\n)
    FakeLLM.with_server(stream(body)) do |provider, _requests|
      expect_raises(CrystalLLM::RateLimitError, /Slow down/) { StreamingSpec.complete(provider) }
    end
  end

  ["not an event\n", %({"note": "still working"}\n), %(data: {"content": ""}\n\n)].each do |line|
    it "keeps the error when #{line.inspect} follows it in the same read" do
      FakeLLM.with_server(stream(EVENT + ERROR + line)) do |provider, _requests|
        expect_raises(CrystalLLM::ServerError, /Internal error encountered/) { StreamingSpec.complete(provider) }
      end
    end
  end

  it "raises rather than drop a bare JSON body too large to read" do
    body = %(#{EVENT}{"error": {"message": "#{"x" * StreamingSpec::LIMIT}"}}\n)
    FakeLLM.with_server(stream(body)) do |provider, _requests|
      expect_raises(CrystalLLM::Error, /exceeds #{StreamingSpec::LIMIT} bytes/) { StreamingSpec.complete(provider) }
    end
  end

  it "raises rather than drop a bare JSON body of many lines too large to read" do
    lines = %("x": "#{"x" * 1000}",\n) * (StreamingSpec::LIMIT // 1000)
    body = %(#{EVENT}{\n#{lines}"error": {"message": "late"}}\n)
    FakeLLM.with_server(stream(body)) do |provider, _requests|
      expect_raises(CrystalLLM::Error, /exceeds #{StreamingSpec::LIMIT} bytes/) { StreamingSpec.complete(provider) }
    end
  end

  it "ignores a line that is not valid UTF-8" do
    body = IO::Memory.new
    body << EVENT
    body.write(Bytes[0x7B, 0xFF, 0xFE, 0x0A])
    body << FINISHED
    FakeLLM.with_server(stream(String.new(body.to_slice))) do |provider, _requests|
      StreamingSpec.complete(provider).content.should eq(" Cui!")
    end
  end

  it "raises the error wherever the reads are cut" do
    body = (EVENT + ERROR).to_slice

    (1...body.size).each do |cut|
      feed = StreamingSpec::Feed.new

      expect_raises(CrystalLLM::ServerError, /Internal error encountered/) do
        feed.read(body[0, cut])
        feed.read(body[cut..])
      end
      feed.contents.should eq([" Cui"])
    end
  end

  it "finds the error after other lines the stream does not understand" do
    body = "#{EVENT}not an event\n{\"note\": \"still working\"}\n#{ERROR}"
    FakeLLM.with_server(stream(body)) do |provider, _requests|
      expect_raises(CrystalLLM::ServerError, /Internal error encountered/) { StreamingSpec.complete(provider) }
    end
  end

  ["not an event\n", %({"note": "still working"}\n), %({"error": null}\n), %({"error": "unfinished\n),
   "<html></html>\n", "[1, 2]\n"].each do |line|
    it "ignores #{line.inspect} as a line the stream does not understand" do
      FakeLLM.with_server(stream(EVENT + line + FINISHED)) do |provider, _requests|
        StreamingSpec.complete(provider).content.should eq(" Cui!")
      end
    end
  end

  {% for row in [
                  {"vertexai", CrystalLLM::Providers::VertexAI, "gemini", CrystalLLM::Providers::VertexAI::Gemini},
                  {"openai", CrystalLLM::Providers::OpenAI, "responses", CrystalLLM::Providers::OpenAI::Responses},
                  {"anthropic", CrystalLLM::Providers::Anthropic, "anthropic", CrystalLLM::Protocols::Anthropic},
                  {"xai", CrystalLLM::Providers::XAI, "responses", CrystalLLM::Providers::XAI::Responses},
                  {"openrouter", CrystalLLM::Providers::OpenRouter, "chat_completions", CrystalLLM::Providers::OpenRouter::ChatCompletions},
                  {"mistral", CrystalLLM::Providers::Mistral, "chat_completions", CrystalLLM::Providers::Mistral::ChatCompletions},
                ] %}
    it "raises it on {{ row[0].id }} through {{ row[2].id }}" do
      provider = {{ row[1] }}.new(TrailingErrorSpec.config)
      (provider.protocols[{{ row[2] }}] <= {{ row[3] }}).should be_true
      protocol = {{ row[3] }}.new(provider)
      body = %(#{EVENT}{"error": {"code": 500, "type": "server_error", "message": "Internal error encountered."}}\n)

      expect_raises(CrystalLLM::ServerError, /Internal error encountered/) { protocol.spec_read_stream(body) }
    end
  {% end %}

  it "does not retry a stream that already delivered text" do
    FakeLLM.with_server(stream(EVENT + ERROR)) do |provider, requests|
      provider.config.max_retries = 2

      expect_raises(CrystalLLM::ServerError) { StreamingSpec.complete(provider) }
      requests.size.should eq(1)
    end
  end

  it "retries an error that arrives before anything was delivered" do
    replies = [stream(": waiting\n\n#{ERROR}"), stream(%(data: {"content": "Done","finish_reason": "stop"}\n\n))]
    FakeLLM.with_server(replies) do |provider, requests|
      StreamingSpec.complete(provider).content.should eq("Done")
      requests.size.should eq(2)
    end
  end

  it "records the attempt as failed" do
    FakeLLM.with_server(stream(EVENT + ERROR)) do |provider, _requests|
      recorded = [] of CrystalLLM::Accounting::Usage::Entry

      expect_raises(CrystalLLM::ServerError) { StreamingSpec.complete(provider, usage_recorder: recorder(recorded)) }

      recorded.map(&.status).should eq(["failed"])
    end
  end

  it "keeps the usage the stream reported before the error" do
    counted = %(data: {"model": "fake-1","content": " Cui","usage": {"input": 12,"output": 3}}\n\n)
    FakeLLM.with_server(stream(counted + ERROR)) do |provider, _requests|
      recorded = [] of CrystalLLM::Accounting::Usage::Entry

      expect_raises(CrystalLLM::ServerError) { StreamingSpec.complete(provider, usage_recorder: recorder(recorded)) }

      recorded.map(&.status).should eq(["failed"])
      recorded.first.tokens.input.should eq(12)
      recorded.first.tokens.output.should eq(3)
    end
  end
end
