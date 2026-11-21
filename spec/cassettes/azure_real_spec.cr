# Crystal-only: parses recorded Azure AI Foundry responses.

# Parses responses Azure AI Foundry really sent, kept under
# spec/fixtures/cassettes/azure/ (taken from ruby_llm's recorded cassettes),
# through Azure's Chat Completions dialect:
#
# - chat_*.json      -> parse_completion_body
# - stream_*.sse     -> a streamed completion, through a local server
# - embedding_*.json -> parse_embedding_response
#
# Bodies holding non-ASCII text are stored Base64-encoded; they are decoded
# before use.
require "../spec_helper"
require "../support/azure_provider"
require "base64"

private FIXTURE_DIR = File.expand_path("../fixtures/cassettes/azure", __DIR__)

private MODEL_ID = "grok-4-1-fast-non-reasoning"

private def cassette(name : String) : String
  raw = File.read(File.join(FIXTURE_DIR, name))
  return raw if name.ends_with?(".sse")

  raw = raw.strip
  raw.starts_with?('{') || raw.starts_with?('[') ? raw : Base64.decode_string(raw)
end

private def response(name : String) : CrystalLLM::Transport::Response
  AzureSpec.response(JSON.parse(cassette(name)))
end

private def completion(name : String) : CrystalLLM::Message
  reply = response(name)
  AzureSpec.chat_completions(model: AzureSpec.model(MODEL_ID)).probe_parse_completion_body(reply.body, raw: reply).not_nil!
end

private def stream(name : String) : {CrystalLLM::Message, Array(CrystalLLM::Chunk)}
  chunks = [] of CrystalLLM::Chunk
  message = nil
  AzureSpec.with_server(FakeLLM::Reply.new(body: cassette(name), content_type: "text/event-stream")) do |base, requests|
    provider = AzureSpec.provider(base)
    message = provider.complete([AzureSpec.user("hi")], tools: AzureSpec.tools, temperature: nil,
      model: AzureSpec.model(MODEL_ID), protocol: "chat_completions") { |chunk| chunks << chunk }
    requests.first.resource.should eq("/models/chat/completions?api-version=2024-05-01-preview")
  end
  {message.not_nil!, chunks}
end

describe "Azure real responses" do
  describe "completions" do
    it "chat_1.json: reads a text answer and its tokens" do
      message = completion("chat_1.json")

      message.role.should eq("assistant")
      message.content.should eq("Paris")
      message.model_id.should eq(MODEL_ID)
      message.tokens.input.should eq(7)
      message.tokens.output.should eq(1)
    end

    it "chat_2.json: reads a tool call and its arguments" do
      message = completion("chat_2.json")

      message.tool_calls.size.should eq(1)
      call = message.tool_calls.values.first
      call.provider_call_id.should eq("call_67489799")
      call.name.should eq("content_returning")
      call.arguments["query"].should eq("test data")
      message.tokens.input.should eq(211)
      message.tokens.output.should eq(27)
    end

    it "chat_3.json: reads non-ASCII text from a body stored Base64-encoded" do
      message = completion("chat_3.json")

      message.content.to_s.should contain("Processed: test data")
      message.content.to_s.should contain("\u{1F48E}")
      # prompt 510 (254 text + 256 image tokens, nothing cached), completion 13
      message.tokens.input.should eq(510)
      message.tokens.output.should eq(13)
      message.tokens.cache_read.should eq(0)
    end

    it "chat_4.json: reads a numeric answer" do
      message = completion("chat_4.json")

      message.content.should eq("4")
      message.tokens.input.should eq(7)
      message.tokens.output.should eq(1)
    end
  end

  describe "streams" do
    it "stream_1.sse: assembles the text deltas and the usage of the last event" do
      message, chunks = stream("stream_1.sse")

      chunks.should_not be_empty
      message.content.should eq("1, 2, 3.")
      message.model_id.should eq(MODEL_ID)
      message.tokens.input.should eq(7)
      message.tokens.output.should eq(8)
    end

    it "stream_2.sse: assembles a streamed tool call" do
      message, chunks = stream("stream_2.sse")

      chunks.should_not be_empty
      message.tool_calls.size.should eq(1)
      call = message.tool_calls.values.first
      call.provider_call_id.should eq("call_08109836")
      call.name.should eq("best_language_to_learn")
      message.tokens.input.should eq(205)
      message.tokens.output.should eq(18)
    end

    it "stream_3.sse: assembles a longer text stream" do
      message, chunks = stream("stream_3.sse")

      chunks.size.should be > 1
      message.content.to_s.should_not be_empty
      message.tool_calls.should be_empty
      message.model_id.should eq(MODEL_ID)
      message.tokens.input.should eq(235)
      message.tokens.output.should eq(38)
    end

    it "stream_4.sse: assembles a streamed tool call" do
      message, _chunks = stream("stream_4.sse")

      message.tool_calls.size.should eq(1)
      call = message.tool_calls.values.first
      call.provider_call_id.should eq("call_04519858")
      call.name.should eq("best_language_to_learn")
      message.tokens.input.should eq(295)
      message.tokens.output.should eq(18)
    end
  end

  describe "embeddings" do
    it "embedding_1.json: reads one vector, flat for a single text" do
      embedding = AzureSpec.chat_completions.parse_embedding_response(response("embedding_1.json"),
        model: "embed-english-v3.0", text: "hello")

      embedding.model.should eq("embed-english-v3.0")
      vector = embedding.vectors.as(Array(Float64))
      vector.size.should eq(1024)
      vector.any? { |value| value != 0.0 }.should be_true
      embedding.tokens.input.should eq(3)
    end
  end
end
