# Crystal-only: parses recorded Perplexity Sonar API responses.

# Parses responses the Perplexity Sonar API really sent, kept under
# spec/fixtures/cassettes/perplexity/ (taken from ruby_llm's recorded
# cassettes), through the Sonar Chat Completions dialect:
#
# - chat_*.json   -> parse_completion_body
# - stream_*.sse  -> a streamed completion, through a local server
require "../providers/perplexity_helper"

private FIXTURE_DIR = File.expand_path("../fixtures/cassettes/perplexity", __DIR__)

private def cassette(name : String) : String
  File.read(File.join(FIXTURE_DIR, name))
end

private def completion(name : String, config : CrystalLLM::Configuration = PerplexitySpec.config) : CrystalLLM::Message
  data = JSON.parse(cassette(name))
  PerplexitySpec.chat_completions(CrystalLLM::Providers::Perplexity.new(config))
    .parse_completion_body(data, raw: CompatSpec.response(data)).not_nil!
end

describe "Perplexity provider real-data parsing" do
  %w[chat_1.json chat_2.json chat_4.json].each do |name|
    it "parses #{name} into an assistant Message with content, tokens, and citations" do
      message = completion(name)

      message.role.should eq("assistant")
      message.content.to_s.should_not be_empty
      message.tokens.input.not_nil!.should be > 0
      message.tokens.output.not_nil!.should be > 0
      message.citations.should_not be_empty
      message.tool_calls.should be_empty
    end
  end

  it "reads the exact values of chat_1" do
    message = completion("chat_1.json")

    message.content.to_s.should contain("Ruby")
    message.tokens.input.should eq(536)
    message.tokens.output.should eq(297)
    message.model.should eq("sonar")
  end

  it "keeps the reasoning of chat_4 in its answer unless asked to split think tags" do
    kept = completion("chat_4.json")
    split = completion("chat_4.json", PerplexitySpec.config.tap(&.split_think_tags=(true)))

    kept.content.to_s.should start_with("<think>")
    split.content.to_s.should_not contain("think>")
    split.content.to_s.should contain("**8**")
    split.thinking.try(&.text).to_s.should contain("5 + 3")
    split.tokens.input.should eq(9)
    split.model.should eq("sonar-reasoning-pro")
  end

  it "accumulates the recorded stream into a Message with content and the final usage" do
    reply = FakeLLM::Reply.new(body: cassette("stream_1.sse"), content_type: "text/event-stream")
    CompatSpec.with_server(reply) do |base, _|
      chunks = [] of CrystalLLM::Chunk
      message = PerplexitySpec.provider(base).complete([PerplexitySpec.user("Count to 3")], tools: CompatSpec.tools,
        temperature: nil, model: PerplexitySpec.model("sonar"), protocol: "chat_completions") { |chunk| chunks << chunk }

      chunks.should_not be_empty
      message.content.to_s.should contain("3")
      message.tokens.output.not_nil!.should be > 0
      message.model.should eq("sonar")
      message.tool_calls.should be_empty
    end
  end
end
