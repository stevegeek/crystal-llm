# Crystal-only: parses recorded Anthropic Messages API responses.

# Parses responses the Anthropic Messages API really sent, kept under
# spec/fixtures/cassettes/anthropic/ (taken from ruby_llm's recorded
# cassettes, claude-haiku-4-5):
#
# - chat_3.json, chat_4.json -> parse_completion_body (a tool_use turn, a text turn)
# - chat_1.json, chat_2.json -> recorded event streams, despite the name
# - stream_*.sse             -> event streams (three tool_use turns, one text turn)
#
# Streams are served by a local server and read by the provider as any
# streamed completion is. Some bodies are stored Base64-encoded; they are
# decoded before use.
require "../protocols/anthropic_helper"
require "base64"

private FIXTURE_DIR = File.expand_path("../fixtures/cassettes/anthropic", __DIR__)

private def cassette(name : String) : String
  body = File.read(File.join(FIXTURE_DIR, name)).strip
  return body if body.starts_with?('{') || event_stream?(body)

  Base64.decode_string(body)
end

private def event_stream?(body : String) : Bool
  body.starts_with?("event:") || body.starts_with?("data:")
end

private def completion(name : String) : CrystalLLM::Message
  body = cassette(name)
  event_stream?(body).should be_false
  AnthropicSpec.parse(body)
end

# Streams a recorded event stream through the provider.
private def stream(name : String) : {CrystalLLM::Message, Array(CrystalLLM::Chunk)}
  body = cassette(name)
  event_stream?(body).should be_true
  stream_body(body)
end

private def stream_body(body : String) : {CrystalLLM::Message, Array(CrystalLLM::Chunk)}
  chunks = [] of CrystalLLM::Chunk
  message = nil
  AnthropicSpec.with_server(FakeLLM::Reply.new(body: body, content_type: "text/event-stream")) do |provider, _requests|
    message = provider.complete([AnthropicSpec.user("Hi")], tools: AnthropicSpec.tools, temperature: nil,
      model: AnthropicSpec.model("claude-haiku-4-5")) { |chunk| chunks << chunk }
  end
  {message.not_nil!, chunks}
end

describe "Anthropic responses as recorded" do
  describe "completions" do
    it "chat_4: a text answer, stored Base64-encoded" do
      message = completion("chat_4.json")

      message.role.should eq("assistant")
      message.content.to_s.should contain("Berlin")
      message.content.to_s.should contain("Temperature")
      message.tool_calls.should be_empty
      message.tokens.input.should eq(748)
      message.tokens.output.should eq(64)
      message.model.should eq("claude-haiku-4-5-20251001")
      message.raw.should be_a(CrystalLLM::Transport::Response)
    end

    it "chat_3: a tool call with its parsed input" do
      message = completion("chat_3.json")

      message.tool_call?.should be_true
      message.tool_calls.size.should eq(1)
      call = message.tool_calls["toolu_01VbeLHMEaVpHF7iASzATfAZ"].not_nil!
      call.name.should eq("weather")
      call.arguments["latitude"].should eq("52.5200")
      call.arguments["longitude"].should eq("13.4050")
      message.finish_reason.should eq("tool_calls")
      message.tokens.input.should eq(633)
      message.tokens.output.should eq(75)
    end

    it "chat_3: reads a cache_creation breakdown of zeros as no cache traffic" do
      message = completion("chat_3.json")

      (message.tokens.cache_write || 0).should eq(0)
      (message.tokens.cache_read || 0).should eq(0)
    end
  end

  describe "streamed completions" do
    it "stream_4: assembles the text deltas and the usage of message_start and message_delta" do
      message, chunks = stream("stream_4.sse")

      message.content.to_s.should contain("Ruby")
      message.content.to_s.should contain("best language")
      chunks.compact_map(&.content).join.should eq(message.content)
      message.tokens.input.should eq(633)
      message.tokens.output.should eq(149)
      message.model.should eq("claude-haiku-4-5-20251001")
    end

    it "stream_1: joins the partial_json fragments of a tool call into its arguments" do
      message, chunks = stream("stream_1.sse")

      message.tool_calls.size.should eq(1)
      call = message.tool_calls["toolu_01KyLFD3L6qKL1RqXTwTFN8A"].not_nil!
      call.name.should eq("weather")
      call.arguments["latitude"].should eq("52.5200")
      call.arguments["longitude"].should eq("13.4050")
      message.finish_reason.should eq("tool_calls")
      message.tokens.input.should eq(633)
      message.tokens.output.should eq(75)
      chunks.any? { |chunk| !chunk.tool_calls.empty? }.should be_true
    end

    it "stream_2: a second tool call" do
      message, _chunks = stream("stream_2.sse")

      call = message.tool_calls["toolu_01Ag111GSmkLi3svXiNXRJ2Q"].not_nil!
      call.name.should eq("weather")
      message.tokens.output.should eq(75)
    end

    it "stream_3: a tool call without arguments" do
      message, _chunks = stream("stream_3.sse")

      call = message.tool_calls["toolu_01BwhgbqSCXXpwLPVWXLXYjZ"].not_nil!
      call.name.should eq("best_language_to_learn")
      call.arguments.should be_empty
      message.tokens.output.should eq(41)
    end

    it "chat_1: a text stream stored Base64-encoded" do
      message, _chunks = stream("chat_1.json")

      message.content.to_s.should contain("Berlin")
      message.tokens.input.should eq(748)
      message.tokens.output.should eq(42)
    end

    it "chat_2: another text stream" do
      message, _chunks = stream("chat_2.json")

      message.content.to_s.should contain("Paris")
      message.tokens.input.should eq(927)
      message.tokens.output.should eq(50)
    end

    it "raises the mapped error of an error event" do
      body = %(event: error\ndata: {"type":"error","error":{"type":"overloaded_error","message":"Overloaded"}}\n\n)

      expect_raises(CrystalLLM::OverloadedError, /Overloaded/) { stream_body(body) }
    end
  end
end
