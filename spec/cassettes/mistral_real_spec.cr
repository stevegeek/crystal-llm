# Crystal-only: parses recorded Mistral API responses.

# Parses responses the Mistral API really sent, kept under
# spec/fixtures/cassettes/mistral/ (taken from ruby_llm's recorded
# cassettes), through Mistral's Chat Completions dialect, its default:
#
# - chat_3.json, chat_4.json -> parse_completion_body
# - chat_1.json, chat_2.json -> streams stored Base64-encoded, decoded and
#                               streamed through a local server
# - stream_*.sse             -> a streamed completion, through a local server
# - embedding_1.json         -> parse_embedding_response
require "../spec_helper"
require "../support/mistral_provider"
require "base64"

private FIXTURE_DIR = File.expand_path("../fixtures/cassettes/mistral", __DIR__)

private def cassette(name : String) : String
  File.read(File.join(FIXTURE_DIR, name))
end

private def response(name : String) : CrystalLLM::Transport::Response
  MistralSpec.response(JSON.parse(cassette(name)))
end

private def completion(name : String) : CrystalLLM::Message
  reply = response(name)
  MistralSpec.chat_completions.parse_completion_body(reply.body, raw: reply).not_nil!
end

private def stream(body : String) : {CrystalLLM::Message, Array(CrystalLLM::Chunk)}
  chunks = [] of CrystalLLM::Chunk
  message = nil
  MistralSpec.with_server(FakeLLM::Reply.new(body: body, content_type: "text/event-stream")) do |provider, requests|
    message = provider.complete([MistralSpec.user("hi")], tools: MistralSpec.tools, temperature: nil,
      model: MistralSpec.model, protocol: "chat_completions") { |chunk| chunks << chunk }
    requests.first.resource.should eq("/v1/chat/completions")
  end
  {message.not_nil!, chunks}
end

describe "Mistral real responses" do
  describe "completions" do
    it "chat_3.json: reads a short text answer and its tokens" do
      message = completion("chat_3.json")

      message.role.should eq("assistant")
      message.tool_calls.should be_empty
      message.content.to_s.should contain("Paris")
      message.model_id.should eq("mistral-small-latest")
      # prompt 22 (nothing cached), completion 38, total 60
      message.tokens.input.should eq(22)
      message.tokens.output.should eq(38)
    end

    it "chat_4.json: reads a long multi-paragraph answer and its tokens" do
      message = completion("chat_4.json")

      message.content.to_s.should contain("Ruby")
      message.tool_calls.should be_empty
      message.model_id.should eq("mistral-small-latest")
      message.tokens.input.should eq(589)
      message.tokens.output.should eq(300)
    end
  end

  describe "streams stored Base64-encoded" do
    it "chat_1.json: assembles the weather answer for Berlin" do
      message, chunks = stream(Base64.decode_string(cassette("chat_1.json")))

      chunks.should_not be_empty
      message.content.should eq(
        "The current weather in Berlin (52.5200, 13.4050) is **15°C** with a wind speed of **10 km/h**.")
      message.tool_calls.should be_empty
      message.model_id.should eq("mistral-small-latest")
      message.tokens.input.should eq(222)
      message.tokens.output.should eq(41)
    end

    it "chat_2.json: assembles the weather answer for Paris" do
      message, chunks = stream(Base64.decode_string(cassette("chat_2.json")))

      chunks.should_not be_empty
      message.content.should eq(
        "The current weather in Paris (48.8575, 2.3514) is **15°C** with a wind speed of **10 km/h**.")
      message.tokens.input.should eq(350)
      message.tokens.output.should eq(40)
    end
  end

  describe "streams" do
    it "stream_3.sse: assembles the text deltas, the role-only first event included" do
      message, chunks = stream(cassette("stream_3.sse"))

      chunks.should_not be_empty
      message.content.should eq("1, 2, 3")
      message.tool_calls.should be_empty
      message.model_id.should eq("mistral-small-latest")
      message.tokens.input.should eq(22)
      message.tokens.output.should eq(8)
    end

    it "stream_4.sse: assembles the text deltas" do
      message, chunks = stream(cassette("stream_4.sse"))

      chunks.should_not be_empty
      message.content.should eq("1, 2, 3")
      message.tokens.input.should eq(22)
      message.tokens.output.should eq(8)
    end

    it "stream_1.sse: assembles a streamed weather tool call and its arguments" do
      message, chunks = stream(cassette("stream_1.sse"))

      chunks.should_not be_empty
      message.tool_calls.size.should eq(1)
      call = message.tool_calls.values.first
      call.provider_call_id.should eq("VC2uL97hE")
      call.name.should eq("weather")
      call.arguments["latitude"].should eq("52.5200")
      call.arguments["longitude"].should eq("13.4050")
      message.model_id.should eq("mistral-small-latest")
      message.tokens.input.should eq(159)
      message.tokens.output.should eq(28)
    end

    it "stream_2.sse: assembles a streamed weather tool call for Paris" do
      message, chunks = stream(cassette("stream_2.sse"))

      chunks.should_not be_empty
      message.tool_calls.size.should eq(1)
      call = message.tool_calls.values.first
      call.provider_call_id.should eq("6ZsbiM2Yb")
      call.name.should eq("weather")
      call.arguments["latitude"].should eq("48.8575")
      call.arguments["longitude"].should eq("2.3514")
      message.tokens.input.should eq(289)
      message.tokens.output.should eq(27)
    end
  end

  describe "embeddings" do
    it "embedding_1.json: gives a single text one flat vector" do
      embedding = MistralSpec.chat_completions.parse_embedding_response(response("embedding_1.json"),
        model: "mistral-embed", text: "hello")

      embedding.model.should eq("mistral-embed")
      embedding.tokens.input.should eq(11)
      vector = embedding.vectors.as(Array(Float64))
      vector.size.should eq(1024)
      vector[0].should be_close(-0.048187255859375, 1e-12)
    end

    it "embedding_1.json: keeps the list shape for a list of texts" do
      embedding = MistralSpec.chat_completions.parse_embedding_response(response("embedding_1.json"),
        model: "mistral-embed", text: ["hello"])

      vectors = embedding.vectors.as(Array(Array(Float64)))
      vectors.size.should eq(1)
      vectors[0].size.should eq(1024)
    end
  end
end
