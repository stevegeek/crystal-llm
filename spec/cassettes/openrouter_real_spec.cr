# Crystal-only: parses recorded OpenRouter API responses.

# Parses responses the OpenRouter API really sent, kept under
# spec/fixtures/cassettes/openrouter/ (taken from ruby_llm's recorded
# cassettes), through OpenRouter's Chat Completions dialect, its default:
#
# - chat_*.json    -> parse_completion_body
# - stream_*.sse   -> a streamed completion, through a local server
# - error_403.json -> parse_error, for an error the upstream provider raised
#
# Some bodies are stored Base64-encoded; they are decoded before use.
require "../spec_helper"
require "../support/openrouter_provider"
require "../support/compatible_providers"
require "base64"

private FIXTURE_DIR = File.expand_path("../fixtures/cassettes/openrouter", __DIR__)

private MODEL_ID = "anthropic/claude-4.5-haiku-20251001"

private def cassette(name : String) : String
  body = File.read(File.join(FIXTURE_DIR, name)).strip
  return body if name.ends_with?(".sse")

  begin
    JSON.parse(body)
    body
  rescue JSON::ParseException
    Base64.decode_string(body.gsub(/\s/, ""))
  end
end

private def response(name : String, status : Int32 = 200) : CrystalLLM::Transport::Response
  CompatSpec.response(JSON.parse(cassette(name)), status: status)
end

private def completion(name : String) : CrystalLLM::Message
  reply = response(name)
  OpenRouterSpec.protocol.parse_completion_body(reply.body, raw: reply).not_nil!
end

private def stream(name : String) : {CrystalLLM::Message, Array(CrystalLLM::Chunk)}
  chunks = [] of CrystalLLM::Chunk
  message = nil
  OpenRouterSpec.with_server(FakeLLM::Reply.new(body: cassette(name), content_type: "text/event-stream")) do |provider, requests|
    message = provider.complete([CompatSpec.user("hi")], tools: CompatSpec.tools, temperature: nil,
      model: OpenRouterSpec.model, protocol: "chat_completions") { |chunk| chunks << chunk }
    requests.first.resource.should eq("/api/v1/chat/completions")
  end
  {message.not_nil!, chunks}
end

describe "OpenRouter real responses" do
  describe "completions" do
    it "chat_1.json: reads an answer without content, with its tokens and cost" do
      message = completion("chat_1.json")

      message.role.should eq("assistant")
      message.content.should be_nil
      message.tool_calls.should be_empty
      message.model_id.should eq(MODEL_ID)
      message.tokens.input.should eq(633)
      message.tokens.output.should eq(9)
      message.tokens.reported_cost.should eq(0.000678)
    end

    it "chat_2.json: reads a text answer and its reasoning tokens" do
      message = completion("chat_2.json")

      message.content.to_s.should contain("5 + 3 = 8")
      message.tool_calls.should be_empty
      message.tokens.input.should eq(45)
      message.tokens.output.should eq(39)
      message.tokens.thinking.should eq(15)
      message.tokens.reported_cost.should eq(0.00024)
    end

    it "chat_3.json: reads a body stored Base64-encoded" do
      message = completion("chat_3.json")

      message.content.to_s.should contain("16")
      message.tokens.input.should eq(67)
      message.tokens.output.should eq(47)
      message.tokens.thinking.should eq(21)
    end

    it "chat_4.json: reads a tool call and decodes its arguments" do
      message = completion("chat_4.json")

      message.tool_calls.size.should eq(1)
      call = message.tool_calls.values.first
      call.name.should eq("any_of_params")
      call.provider_call_id.should eq("toolu_bdrk_01SdFjL2epCuvP6uSeXJa5tq")
      call.arguments["task"].should eq("Review PR")
      call.arguments["status"].should eq("pending")
      message.tokens.input.should eq(646)
      message.tokens.output.should eq(74)
      message.tokens.reported_cost.should eq(0.001016)
    end
  end

  describe "streams" do
    it "stream_2.sse: assembles a text answer and the usage of the last event" do
      message, chunks = stream("stream_2.sse")

      chunks.should_not be_empty
      message.content.to_s.should contain("Ruby")
      message.model_id.should eq(MODEL_ID)
      message.tokens.input.should eq(633)
      message.tokens.output.should eq(210)
      message.tokens.reported_cost.should eq(0.001683)
    end

    it "stream_4.sse: assembles a text answer and its tokens" do
      message, chunks = stream("stream_4.sse")

      chunks.should_not be_empty
      message.content.to_s.should contain("Ruby")
      message.tokens.input.should eq(912)
      message.tokens.output.should eq(121)
    end

    it "stream_1.sse: assembles a streamed tool call" do
      message, chunks = stream("stream_1.sse")

      chunks.should_not be_empty
      message.tool_calls.size.should eq(1)
      call = message.tool_calls.values.first
      call.name.should eq("best_language_to_learn")
      call.provider_call_id.should eq("toolu_bdrk_01XHzDZs8qR74VjLUhitDdUA")
      message.tokens.input.should eq(579)
      message.tokens.output.should eq(41)
    end

    it "stream_3.sse: assembles a streamed tool call" do
      message, chunks = stream("stream_3.sse")

      chunks.should_not be_empty
      message.tool_calls.size.should eq(1)
      message.tool_calls.values.first.name.should eq("best_language_to_learn")
      message.tokens.input.should eq(858)
      message.tokens.output.should eq(41)
    end
  end

  describe "errors" do
    it "error_403.json: joins OpenRouter's message with the one the upstream provider sent" do
      OpenRouterSpec.provider.parse_error(response("error_403.json", status: 403))
        .should eq("Provider returned error - Your credit balance is too low to access the Anthropic API.")
    end
  end
end
