# Crystal-only: parses recorded Vertex AI responses.

# Parses responses Vertex AI really sent, kept under
# spec/fixtures/cassettes/vertexai/ (taken from ruby_llm's recorded cassettes):
#
# - chat_*.json      -> generateContent, through a local server
# - stream_*.sse     -> streamGenerateContent, through a local server
# - embedding_*.json -> predict on a text embedding model
require "../spec_helper"
require "../support/vertexai_provider"

private FIXTURE_DIR = File.expand_path("../fixtures/cassettes/vertexai", __DIR__)

private def cassette(name : String) : String
  File.read(File.join(FIXTURE_DIR, name))
end

private def reply(name : String) : VertexSpec::Handler
  ->(context : HTTP::Server::Context, _request : TransportSpec::Request) do
    context.response.content_type = name.ends_with?(".sse") ? "text/event-stream" : "application/json"
    context.response.print(cassette(name))
  end
end

private def complete(name : String, *, stream : Bool = false) : {CrystalLLM::Message, Array(CrystalLLM::Chunk), String}
  chunks = [] of CrystalLLM::Chunk
  message = nil
  path = ""
  VertexSpec.with_server(reply(name)) do |provider, requests|
    messages = [VertexSpec.user("Hi")]
    model = VertexSpec.model("gemini-2.5-flash")
    message = if stream
                provider.complete(messages, tools: VertexSpec.tools, temperature: nil, model: model) { |chunk| chunks << chunk }
              else
                provider.complete(messages, tools: VertexSpec.tools, temperature: nil, model: model)
              end
    path = requests.first.resource
  end
  {message.not_nil!, chunks, path}
end

private def embedding(name : String, text : String | Array(String)) : CrystalLLM::Embedding
  config = CrystalLLM::Configuration.new
  config.vertexai_project_id = "test-project"
  config.vertexai_location = "us-central1"
  protocol = CrystalLLM::Providers::VertexAI::Gemini.new(CrystalLLM::Providers::VertexAI.new(config))
  protocol.parse_embedding_response(VertexSpec.response(JSON.parse(cassette(name))), model: "text-embedding-004",
    text: text)
end

describe "Vertex AI responses as recorded" do
  describe "generateContent" do
    it "chat_1: a long description of a video, with its cached and thinking tokens" do
      message, _, path = complete("chat_1.json")

      path.should eq("/v1beta1/projects/test-project/locations/us-central1/publishers/google/models/gemini-2.5-flash:generateContent")
      message.role.should eq("assistant")
      message.content.to_s.should contain("serene beach scene")
      message.tool_calls.should be_empty
      message.tokens.cache_read.should eq(2993)
      message.tokens.thinking.should eq(886)
      message.tokens.output.should eq(191 + 886)
      message.model_id.should eq("gemini-2.5-flash")
    end

    it "chat_2: keeps the answer part and drops the thought part" do
      message, _, _ = complete("chat_2.json")

      message.content.should eq("5 + 3 = 8")
      message.tokens.input.should eq(8)
      message.tokens.output.should eq(7 + 35)
      message.tokens.thinking.should eq(35)
      message.model_id.should eq("gemini-3-flash-preview")
    end

    it "chat_3: keeps only the answer part" do
      message, _, _ = complete("chat_3.json")

      message.content.should eq("8 × 2 = 16")
      message.tokens.input.should eq(21)
      message.tokens.output.should eq(8 + 28)
    end

    it "chat_4: a function call with its thought signature and no text" do
      message, _, _ = complete("chat_4.json")

      message.tool_calls.size.should eq(1)
      call = message.tool_calls.values.first
      call.name.should eq("weather")
      call.arguments["latitude"].should eq("52.5200")
      call.arguments["longitude"].should eq("13.4050")
      call.thought_signature.should_not be_nil
      message.content.should eq("")
      message.tokens.input.should eq(70)
      message.tokens.output.should eq(17 + 53)
    end
  end

  describe "streamGenerateContent" do
    it "stream_1: text joined into the answer" do
      message, chunks, path = complete("stream_1.sse", stream: true)

      path.should end_with("gemini-2.5-flash:streamGenerateContent?alt=sse")
      chunks.should_not be_empty
      message.content.should eq("1\n2\n3")
      message.tokens.input.should eq(7)
      message.tokens.output.should eq(5 + 21)
      message.model_id.should eq("gemini-2.5-flash")
    end

    it "stream_2: text joined into the answer" do
      message, _, _ = complete("stream_2.sse", stream: true)

      message.content.should eq("1\n2\n3")
      message.tokens.output.should eq(5 + 20)
    end

    it "stream_3: a streamed function call" do
      message, _, _ = complete("stream_3.sse", stream: true)

      call = message.tool_calls.values.first
      call.name.should eq("weather")
      call.arguments["latitude"].should eq("52.5200")
      call.thought_signature.should_not be_nil
      message.tokens.input.should eq(70)
      message.tokens.output.should eq(17 + 66)
    end

    it "stream_4: a streamed function call" do
      message, _, _ = complete("stream_4.sse", stream: true)

      call = message.tool_calls.values.first
      call.arguments["latitude"].should eq("48.8575")
      call.arguments["longitude"].should eq("2.3514")
      message.tokens.input.should eq(190)
      message.tokens.output.should eq(16 + 46)
    end
  end

  describe "predict" do
    it "embedding_1 and embedding_2: one vector per text, and the token counts summed" do
      %w[embedding_1.json embedding_2.json].each do |name|
        result = embedding(name, %w[a b c])

        result.vectors.as(Array(Array(Float64))).map(&.size).should eq([768, 768, 768])
        result.tokens.input.should eq(4)
      end
    end

    it "embedding_3 and embedding_4: the vector of a single text" do
      {"embedding_3.json" => 3, "embedding_4.json" => 10}.each do |name, tokens|
        result = embedding(name, "text")

        result.vectors.as(Array(Float64)).size.should eq(768)
        result.tokens.input.should eq(tokens)
      end
    end
  end
end
