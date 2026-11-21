# Crystal-only: parses recorded Gemini API responses.

# Parses responses the Gemini API really sent, kept under
# spec/fixtures/cassettes/gemini/ (taken from ruby_llm's recorded cassettes):
#
# - chat_*.json      -> parse_completion_body
# - stream_*.sse     -> a streamed completion, through a local server
# - embedding_*.json -> parse_embedding_response
# - image_*.json     -> parse_image_response
require "../spec_helper"
require "../support/gemini_provider"

private FIXTURE_DIR = File.expand_path("../fixtures/cassettes/gemini", __DIR__)

private def cassette(name : String) : String
  File.read(File.join(FIXTURE_DIR, name))
end

private def cassettes(pattern : String) : Array(String)
  Dir.glob(File.join(FIXTURE_DIR, pattern)).sort!.map { |path| File.basename(path) }
end

private def response(name : String) : CrystalLLM::Transport::Response
  GeminiSpec.response(JSON.parse(cassette(name)))
end

private def completion(name : String) : CrystalLLM::Message
  reply = response(name)
  GeminiSpec.protocol.parse_completion_body(reply.body, raw: reply).not_nil!
end

# Streams a recorded event stream through the provider.
private def stream(name : String) : {CrystalLLM::Message, Array(CrystalLLM::Chunk)}
  chunks = [] of CrystalLLM::Chunk
  message = nil
  GeminiSpec.with_server(FakeLLM::Reply.new(body: cassette(name), content_type: "text/event-stream")) do |provider, _|
    message = provider.complete([GeminiSpec.user("Hi")], tools: GeminiSpec.tools, temperature: nil,
      model: GeminiSpec.model) { |chunk| chunks << chunk }
  end
  {message.not_nil!, chunks}
end

describe "Gemini responses as recorded" do
  describe "generateContent" do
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

    it "chat_1: structured JSON text, with its thinking tokens" do
      message = completion("chat_1.json")

      message.content.should eq(%({"name":"John","age":30}))
      message.tool_calls.should be_empty
      # The output counts the candidate tokens (10) and the thoughts (250).
      message.tokens.input.should eq(13)
      message.tokens.output.should eq(260)
      message.tokens.thinking.should eq(250)
      message.model.should eq("gemini-3-flash-preview")
    end

    it "chat_2: a function call with its thought signature and no text" do
      message = completion("chat_2.json")

      message.tool_calls.size.should eq(1)
      call = message.tool_calls.values.first
      call.name.should eq("array_params")
      call.arguments["tags"].as_a.map(&.as_s).should eq(%w[red blue])
      call.thought_signature.should_not be_nil
      message.content.should eq("")
      message.tokens.input.should eq(63)
      message.tokens.output.should eq(18 + 77)
      message.tokens.thinking.should eq(77)
      message.model.should eq("gemini-2.5-flash")
    end

    it "chat_3: a one-word answer to a multimodal prompt" do
      message = completion("chat_3.json")

      message.content.should eq("Ruby")
      message.tool_calls.should be_empty
      message.tokens.input.should eq(51)
      message.tokens.output.should eq(1 + 26)
      message.tokens.thinking.should eq(26)
    end

    it "chat_4: a long description of a video" do
      message = completion("chat_4.json")

      message.content.to_s.should contain("beach scene")
      message.tokens.input.should eq(4119)
      message.tokens.output.should eq(239 + 959)
      message.tokens.thinking.should eq(959)
    end
  end

  describe "streamGenerateContent" do
    cassettes("stream_*.sse").each do |name|
      it "assembles #{name} into a Message with content or tool calls" do
        message, chunks = stream(name)

        chunks.should_not be_empty
        message.role.should eq("assistant")
        (!message.content.to_s.empty? || !message.tool_calls.empty?).should be_true
        message.tokens.output.not_nil!.should be > 0
      end
    end

    it "stream_2: text deltas joined into the answer" do
      message, chunks = stream("stream_2.sse")

      chunks.size.should eq(2)
      message.content.should eq("Based on my analysis, the best language to learn is Ruby.")
      message.tokens.input.should eq(141)
      message.tokens.output.should eq(13)
      message.model.should eq("gemini-2.5-flash")
    end

    it "stream_4: text deltas joined into the answer" do
      message, chunks = stream("stream_4.sse")

      chunks.size.should eq(2)
      message.content.should eq("The best language to learn is Ruby.")
      message.tokens.input.should eq(215)
      message.tokens.output.should eq(8)
    end

    it "stream_1: a function call with its thinking tokens" do
      message, chunks = stream("stream_1.sse")

      chunks.size.should eq(1)
      message.tool_calls.size.should eq(1)
      message.tool_calls.values.first.name.should eq("best_language_to_learn")
      message.tool_calls.values.first.thought_signature.should_not be_nil
      message.tokens.thinking.should eq(43)
    end

    it "stream_3: a function call with its thinking tokens" do
      message, chunks = stream("stream_3.sse")

      chunks.size.should eq(1)
      message.tool_calls.size.should eq(1)
      message.tool_calls.values.first.name.should eq("best_language_to_learn")
      message.tokens.thinking.should eq(40)
    end
  end

  describe "batchEmbedContents" do
    it "keeps one vector per text for several texts" do
      embedding = GeminiSpec.protocol.parse_embedding_response(response("embedding_1.json"),
        model: "text-embedding-004", text: %w[a b c])

      embedding.model.should eq("text-embedding-004")
      vectors = embedding.vectors.as(Array(Array(Float64)))
      vectors.size.should eq(3)
      vectors.each { |row| row.size.should eq(768) }
      vectors[0][0].should be_close(-0.008762145, 1e-9)
    end

    it "does not flatten several vectors for a single text" do
      embedding = GeminiSpec.protocol.parse_embedding_response(response("embedding_1.json"),
        model: "text-embedding-004", text: "single")

      embedding.vectors.should be_a(Array(Array(Float64)))
    end
  end

  describe "predict (Imagen)" do
    it "reads the generated image" do
      image = GeminiSpec.protocol(GeminiSpec.model("imagen-4.0-generate-001"))
        .parse_image_response(response("image_1.json"), model: "imagen-4.0-generate-001").not_nil!

      image.base64?.should be_true
      image.mime_type.should eq("image/png")
      image.model.should eq("imagen-4.0-generate-001")
      image.to_blob[0, 8].should eq(Bytes[0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a])
    end
  end
end
