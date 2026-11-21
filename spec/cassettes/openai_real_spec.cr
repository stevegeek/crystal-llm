# Crystal-only: parses recorded OpenAI API responses.

# Parses responses the OpenAI API really sent, kept under
# spec/fixtures/cassettes/openai/ (taken from ruby_llm's recorded cassettes):
#
# - chat_*.json          -> parse_completion_body
# - stream_*.sse         -> a streamed completion, through a local server
# - embedding_*.json     -> parse_embedding_response
# - image_*.json         -> parse_image_response
# - moderation_*.json    -> parse_moderation_response
# - transcription_*.json -> parse_transcription_response
#
# Some bodies are stored Base64-encoded; they are decoded before use.
require "../spec_helper"
require "../support/openai_provider"
require "base64"

private FIXTURE_DIR = File.expand_path("../fixtures/cassettes/openai", __DIR__)

private def cassette(name : String) : String
  body = File.read(File.join(FIXTURE_DIR, name)).strip
  begin
    JSON.parse(body)
    body
  rescue JSON::ParseException
    decoded = Base64.decode_string(body)
    JSON.parse(decoded)
    decoded
  end
end

private def cassettes(pattern : String) : Array(String)
  Dir.glob(File.join(FIXTURE_DIR, pattern)).sort!.map { |path| File.basename(path) }
end

private def protocol : CrystalLLM::Protocols::ChatCompletions
  OpenAISpec.chat_completions
end

private def response(name : String) : CrystalLLM::Transport::Response
  OpenAISpec.response(JSON.parse(cassette(name)))
end

private def completion(name : String) : CrystalLLM::Message
  reply = response(name)
  protocol.parse_completion_body(reply.body, raw: reply).not_nil!
end

# Streams a recorded event stream through the provider.
private def stream(body : String) : {CrystalLLM::Message, Array(CrystalLLM::Chunk)}
  chunks = [] of CrystalLLM::Chunk
  message = nil
  OpenAISpec.with_server(FakeLLM::Reply.new(body: body, content_type: "text/event-stream")) do |provider, _requests|
    message = provider.complete([OpenAISpec.user("Hi")], tools: OpenAISpec.tools, temperature: nil,
      model: OpenAISpec.model, protocol: "chat_completions") { |chunk| chunks << chunk }
  end
  {message.not_nil!, chunks}
end

describe "OpenAI responses as recorded" do
  describe "chat completions" do
    cassettes("chat_*.json").each do |name|
      it "parses #{name} into a Message with content or tool calls and token counts" do
        message = completion(name)

        message.role.should eq("assistant")
        (!message.content.to_s.empty? || !message.tool_calls.empty?).should be_true
        message.tokens.input.not_nil!.should be > 0
        message.tokens.output.not_nil!.should be > 0
        message.raw.should be_a(CrystalLLM::Transport::Response)
        message.model.should_not be_nil
      end
    end

    it "chat_1: a text answer, with its reasoning tokens" do
      message = completion("chat_1.json")

      message.content.to_s.should contain("Matsumoto")
      message.content.to_s.should contain("Ruby")
      message.tool_calls.should be_empty
      message.finish_reason.should eq("stop")
      message.tokens.input.should eq(16)
      message.tokens.output.should eq(231)
      message.tokens.thinking.should eq(192)
      message.model.should eq("gpt-5-nano-2025-08-07")
    end

    it "chat_3: a tool call" do
      message = completion("chat_3.json")

      message.tool_calls.size.should eq(1)
      call = message.tool_calls["call_dSDD7i1GOvG8xvULDlvK6UR4"].not_nil!
      call.name.should eq("calculator")
      call.arguments["expression"].should eq("123*456")
      message.finish_reason.should eq("tool_calls")
      message.tokens.input.should eq(53)
      message.tokens.output.should eq(16)
    end

    it "chat_2: a body stored Base64-encoded" do
      message = completion("chat_2.json")

      message.content.to_s.should contain("1995")
      message.tokens.input.should eq(63)
      message.tokens.output.should eq(218)
    end
  end

  describe "streamed completions" do
    cassettes("stream_*.sse").each do |name|
      it "assembles #{name} into a Message with content or tool calls and token counts" do
        message, chunks = stream(File.read(File.join(FIXTURE_DIR, name)))

        chunks.should_not be_empty
        message.role.should eq("assistant")
        (!message.content.to_s.empty? || !message.tool_calls.empty?).should be_true
        message.tokens.output.not_nil!.should be > 0
        message.model.should_not be_nil
      end
    end

    it "stream_1: a tool call" do
      message, _chunks = stream(File.read(File.join(FIXTURE_DIR, "stream_1.sse")))

      message.tool_calls.size.should eq(1)
      message.tool_calls.values.first.name.should eq("best_language_to_learn")
      message.tool_calls.values.first.provider_call_id.should eq("call_zRV1UCqTjhsNkYgdCcDDN7W0")
      message.tokens.output.should eq(150)
      message.tokens.thinking.should eq(128)
    end

    it "stream_3: text deltas" do
      message, chunks = stream(File.read(File.join(FIXTURE_DIR, "stream_3.sse")))

      message.content.should eq("1, 2, 3")
      chunks.compact_map(&.content).join.should eq("1, 2, 3")
      message.tokens.input.should eq(14)
      message.tokens.output.should eq(7)
    end
  end

  describe "embeddings" do
    cassettes("embedding_*.json").each do |name|
      it "parses #{name} into an Embedding with one vector" do
        embedding = protocol.parse_embedding_response(response(name), model: "text-embedding-3-small",
          text: "ruby")

        embedding.model.should eq("text-embedding-3-small")
        embedding.tokens.input.not_nil!.should be > 0
        vector = embedding.vectors.as(Array(Float64))
        vector.size.should eq(1536)
        vector.any? { |value| value != 0.0 }.should be_true
      end
    end
  end

  describe "images" do
    cassettes("image_*.json").each do |name|
      it "parses #{name} into an Image with a URL or Base64 data" do
        image = protocol.parse_image_response(response(name), model: "dall-e-3").not_nil!

        image.model.should eq("dall-e-3")
        (!image.url.to_s.empty? || !image.data.to_s.empty?).should be_true
      end
    end

    it "image_4: a hosted image with its revised prompt" do
      image = protocol.parse_image_response(response("image_4.json"), model: "dall-e-3").not_nil!

      image.url.to_s.should start_with("https://")
      image.base64?.should be_false
      image.revised_prompt.to_s.should contain("Siamese")
    end

    it "image_2: a Base64 image with its usage" do
      image = protocol.parse_image_response(response("image_2.json"), model: "gpt-image-1").not_nil!

      image.base64?.should be_true
      image.tokens.input.should eq(221)
      image.tokens.output.should eq(272)
    end
  end

  describe "moderations" do
    cassettes("moderation_*.json").each do |name|
      it "parses #{name} into a Moderation with results" do
        moderation = protocol.parse_moderation_response(response(name), model: "omni-moderation-latest")

        moderation.model.should eq("omni-moderation-latest")
        moderation.id.to_s.should_not be_empty
        moderation.results.should_not be_empty
        moderation.category_scores.should_not be_empty
      end
    end

    it "moderation_1: nothing flagged" do
      moderation = protocol.parse_moderation_response(response("moderation_1.json"),
        model: "omni-moderation-latest")

      moderation.id.should eq("modr-7927")
      moderation.flagged?.should be_false
      moderation.flagged_categories.should be_empty
    end
  end

  describe "transcriptions" do
    cassettes("transcription_*.json").each do |name|
      it "parses #{name} into a Transcription with text" do
        transcription = protocol.parse_transcription_response(response(name), model: "whisper-1")

        transcription.model.should eq("whisper-1")
        transcription.text.to_s.should_not be_empty
      end
    end

    it "transcription_1: text, segments, and token usage" do
      transcription = protocol.parse_transcription_response(response("transcription_1.json"),
        model: "gpt-4o-transcribe")

      transcription.text.should eq("Ruby")
      transcription.segments.not_nil!.should_not be_empty
      transcription.tokens.input.should eq(11)
      transcription.tokens.output.should eq(75)
    end

    it "transcription_2: billed by duration, without segments" do
      transcription = protocol.parse_transcription_response(response("transcription_2.json"), model: "whisper-1")

      transcription.text.should eq("Ruby")
      transcription.segments.should be_nil
      transcription.tokens.audio_seconds.should eq(2)
    end
  end
end
