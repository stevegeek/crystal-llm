# Crystal-only: parses recorded xAI API responses.

# Parses responses the xAI API really sent, kept under
# spec/fixtures/cassettes/xai/ (taken from ruby_llm's recorded cassettes).
# They were recorded against xAI's Chat Completions endpoint, so they go
# through the Chat Completions dialect (`protocol: "chat_completions"`), not
# the Responses one xAI defaults to:
#
# - chat_3.json, chat_4.json -> parse_completion_body
# - chat_1.json, chat_2.json -> streams stored Base64-encoded, decoded and
#                               streamed through a local server
# - stream_*.sse             -> a streamed completion, through a local server
require "../spec_helper"
require "../support/xai_provider"
require "../support/compatible_providers"
require "base64"

private FIXTURE_DIR = File.expand_path("../fixtures/cassettes/xai", __DIR__)

private def cassette(name : String) : String
  File.read(File.join(FIXTURE_DIR, name))
end

private def completion(name : String) : CrystalLLM::Message
  data = JSON.parse(cassette(name))
  XAISpec.chat_completions(XAISpec.model("grok-4-1-fast-non-reasoning"))
    .parse_completion_body(data, raw: CompatSpec.response(data)).not_nil!
end

private def stream(body : String, model id : String = "grok-4-1-fast-non-reasoning") : {CrystalLLM::Message, Array(CrystalLLM::Chunk)}
  chunks = [] of CrystalLLM::Chunk
  message = nil
  XAISpec.with_server(FakeLLM::Reply.new(body: body, content_type: "text/event-stream")) do |provider, requests|
    message = provider.complete([CompatSpec.user("hi")], tools: CompatSpec.tools, temperature: nil,
      model: XAISpec.model(id), protocol: "chat_completions") { |chunk| chunks << chunk }
    requests.first.resource.should eq("/v1/chat/completions")
  end
  {message.not_nil!, chunks}
end

describe "xAI real responses" do
  describe "completions" do
    it "chat_4.json: reads a text answer and its cached tokens" do
      message = completion("chat_4.json")

      message.role.should eq("assistant")
      message.content.should eq("The three dice rolls are: 1, 2, 3.")
      message.tool_calls.should be_empty
      message.model_id.should eq("grok-4-1-fast-non-reasoning")
      # prompt 469 (cached 387), completion 15
      message.tokens.input.should eq(82)
      message.tokens.output.should eq(15)
      message.tokens.cache_read.should eq(387)
    end

    it "chat_3.json: reads the dice_roll tool calls and their tokens" do
      message = completion("chat_3.json")

      message.tool_calls.values.map(&.provider_call_id).should eq(%w[call_54544263 call_49596947 call_79689396])
      message.tool_calls.values.map(&.name).uniq.should eq(["dice_roll"])
      message.model_id.should eq("grok-4-1-fast-non-reasoning")
      # prompt 387 (cached 159), completion 45
      message.tokens.input.should eq(228)
      message.tokens.output.should eq(45)
      message.tokens.cache_read.should eq(159)
    end
  end

  describe "streams stored Base64-encoded" do
    it "chat_1.json: assembles the text answer and the usage of the last event" do
      message, chunks = stream(Base64.decode_string(cassette("chat_1.json")))

      chunks.should_not be_empty
      message.content.to_s.should contain("current")
      message.model_id.should eq("grok-4-1-fast-non-reasoning")
      # prompt 493 (cached 158), completion 29
      message.tokens.input.should eq(335)
      message.tokens.output.should eq(29)
      message.tokens.cache_read.should eq(158)
    end

    it "chat_2.json: assembles a text answer" do
      message, chunks = stream(Base64.decode_string(cassette("chat_2.json")))

      chunks.should_not be_empty
      message.content.to_s.should_not be_empty
      # prompt 627 (cached 551), completion 29
      message.tokens.input.should eq(76)
      message.tokens.output.should eq(29)
      message.tokens.cache_read.should eq(551)
    end
  end

  describe "streams" do
    it "stream_4.sse: assembles a short text answer" do
      message, chunks = stream(cassette("stream_4.sse"))

      chunks.should_not be_empty
      message.content.should eq("1, 2, 3.")
      # prompt 175 (cached 161), completion 8
      message.tokens.input.should eq(14)
      message.tokens.output.should eq(8)
      message.tokens.cache_read.should eq(161)
    end

    it "stream_3.sse: assembles a long reasoning model's answer, counting output from the total" do
      message, chunks = stream(cassette("stream_3.sse"), model: "grok-3-mini-high")

      chunks.should_not be_empty
      text = message.content.to_s
      text.size.should eq(1689)
      text.should start_with("To see your future self")
      # prompt 50 (cached 49), completion 360, reasoning 3790, total 4200:
      # the output is what the total says was generated, 4200 - 50.
      message.tokens.input.should eq(1)
      message.tokens.output.should eq(4150)
      message.tokens.cache_read.should eq(49)
      message.tokens.thinking.should eq(3790)
    end

    it "stream_1.sse: assembles the weather tool call from one delta" do
      message, chunks = stream(cassette("stream_1.sse"))

      chunks.should_not be_empty
      message.tool_calls.size.should eq(1)
      call = message.tool_calls.values.first
      call.provider_call_id.should eq("call_27949965")
      call.name.should eq("weather")
      call.arguments["latitude"].should eq("52.5200")
      call.arguments["longitude"].should eq("13.4050")
      # prompt 417 (cached 158), completion 40
      message.tokens.output.should eq(40)
      message.tokens.cache_read.should eq(158)
    end

    it "stream_2.sse: assembles the weather tool call for Paris" do
      message, _chunks = stream(cassette("stream_2.sse"))

      message.tool_calls.size.should eq(1)
      call = message.tool_calls.values.first
      call.name.should eq("weather")
      call.arguments["latitude"].should eq("48.8575")
      call.arguments["longitude"].should eq("2.3514")
      message.tokens.output.should eq(40)
    end
  end
end
