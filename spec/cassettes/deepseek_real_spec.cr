# Crystal-only: parses recorded DeepSeek API responses.

# Parses responses the DeepSeek API really sent, kept under
# spec/fixtures/cassettes/deepseek/ (taken from ruby_llm's recorded cassettes):
#
# - chat_*.json        -> a completion, through a local server
# - chat_stream_*.sse,
#   stream_*.sse       -> a streamed completion, through a local server
require "../spec_helper"
require "../support/compatible_providers"

private FIXTURE_DIR = File.expand_path("../fixtures/cassettes/deepseek", __DIR__)

private def fixture(name : String) : String
  File.read(File.join(FIXTURE_DIR, name))
end

private def model(id : String) : CrystalLLM::Model
  CompatSpec.model(id, "deepseek")
end

private def provider(base : String) : CrystalLLM::Providers::DeepSeek
  CrystalLLM::Providers::DeepSeek.new(CompatSpec.config do |config|
    config.deepseek_api_key = "test"
    config.deepseek_api_base = base
  end)
end

private def complete(name : String, model id : String = "deepseek-v4-flash") : CrystalLLM::Message
  message = nil
  CompatSpec.with_server(FakeLLM.json(fixture(name))) do |base, _|
    message = provider(base).complete([CompatSpec.user("hi")], tools: CompatSpec.tools, temperature: nil,
      model: model(id))
  end
  message.not_nil!
end

private def stream(name : String, model id : String) : {CrystalLLM::Message, Array(CrystalLLM::Chunk)}
  reply = FakeLLM::Reply.new(body: fixture(name), content_type: "text/event-stream")
  chunks = [] of CrystalLLM::Chunk
  message = nil
  CompatSpec.with_server(reply) do |base, requests|
    message = provider(base).complete([CompatSpec.user("hi")], tools: CompatSpec.tools, temperature: nil,
      model: model(id)) { |chunk| chunks << chunk }
    requests.first.resource.should eq("/chat/completions")
  end
  {message.not_nil!, chunks}
end

describe "DeepSeek real responses" do
  describe "completions" do
    it "chat_3.json: reads a text answer and DeepSeek's cache-aware token counts" do
      message = complete("chat_3.json")

      message.role.should eq("assistant")
      message.content.to_s.should contain("weather")
      message.tool_calls.should be_empty
      # prompt 28 (cache hit 0, miss 28), completion 168
      message.tokens.input.should eq(28)
      message.tokens.output.should eq(168)
      message.tokens.cache_read.should eq(0)
      message.model_id.should eq("deepseek-v4-flash")
    end

    it "chat_4.json: reads a long multi-paragraph answer and its tokens" do
      message = complete("chat_4.json")

      message.content.to_s.size.should be > 500
      message.tool_calls.should be_empty
      # prompt 210 (miss 210), completion 393
      message.tokens.input.should eq(210)
      message.tokens.output.should eq(393)
      message.tokens.cache_read.should eq(0)
      message.model_id.should eq("deepseek-v4-flash")
    end
  end

  describe "streams" do
    it "chat_stream_1.sse: assembles the text deltas and the usage of the last event" do
      message, chunks = stream("chat_stream_1.sse", model: "deepseek-v4-flash")

      chunks.should_not be_empty
      message.content.to_s.should contain("Ruby")
      message.tool_calls.should be_empty
      # prompt 342 (cache hit 256, miss 86), completion 137
      message.tokens.input.should eq(86)
      message.tokens.output.should eq(137)
      message.tokens.cache_read.should eq(256)
      message.model_id.should eq("deepseek-v4-flash")
    end

    it "chat_stream_2.sse: assembles the text deltas and counts the cache hits" do
      message, chunks = stream("chat_stream_2.sse", model: "deepseek-v4-flash")

      chunks.should_not be_empty
      message.content.to_s.should contain("Ruby")
      # prompt 539 (cache hit 512, miss 27), completion 115
      message.tokens.input.should eq(27)
      message.tokens.output.should eq(115)
      message.tokens.cache_read.should eq(512)
    end

    it "stream_3.sse: assembles a short text answer and its tokens" do
      message, chunks = stream("stream_3.sse", model: "deepseek-chat")

      chunks.should_not be_empty
      message.content.should eq("1, 2, 3.")
      message.tokens.input.should eq(11)
      message.tokens.output.should eq(8)
    end

    it "stream_4.sse: assembles a short text answer and its tokens" do
      message, chunks = stream("stream_4.sse", model: "deepseek-chat")

      chunks.should_not be_empty
      message.content.should eq("1, 2, 3.")
      message.tokens.input.should eq(11)
      message.tokens.output.should eq(8)
    end

    it "stream_1.sse: assembles a streamed tool call after leading text" do
      message, chunks = stream("stream_1.sse", model: "deepseek-chat")

      chunks.should_not be_empty
      message.tool_calls.size.should eq(1)
      call = message.tool_calls.values.first
      call.name.should eq("best_language_to_learn")
      call.provider_call_id.should eq("call_00_RlrOUgEHoYCTtUFPsGuc1802")
      message.content.to_s.should contain("find that out")
      # prompt 291 (miss 291), completion 39
      message.tokens.input.should eq(291)
      message.tokens.output.should eq(39)
    end

    it "stream_2.sse: assembles a streamed tool call and counts the cache hits" do
      message, chunks = stream("stream_2.sse", model: "deepseek-chat")

      chunks.should_not be_empty
      message.tool_calls.size.should eq(1)
      message.tool_calls.values.first.name.should eq("best_language_to_learn")
      # prompt 495 (cache hit 384, miss 111), completion 31
      message.tokens.input.should eq(111)
      message.tokens.output.should eq(31)
      message.tokens.cache_read.should eq(384)
    end
  end
end
