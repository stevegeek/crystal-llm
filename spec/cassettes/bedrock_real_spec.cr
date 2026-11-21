# Crystal-only: parses recorded Bedrock Converse API responses.

# Parses Converse responses AWS Bedrock really sent, kept under
# spec/fixtures/cassettes/bedrock/ (taken from ruby_llm's recorded
# cassettes). Some bodies are stored Base64-encoded; they are decoded before
# use.
require "../spec_helper"
require "../support/bedrock_provider"

private FIXTURE_DIR = File.expand_path("../fixtures/cassettes/bedrock", __DIR__)

private def cassette(name : String) : JSON::Any
  body = File.read(File.join(FIXTURE_DIR, name)).strip
  body = Base64.decode_string(body) unless body.starts_with?('{')
  JSON.parse(body)
end

private def completion(name : String) : CrystalLLM::Message
  BedrockSpec.converse.parse_completion_body(cassette(name), raw: nil).not_nil!
end

describe "Bedrock real-data parsing" do
  Dir.glob(File.join(FIXTURE_DIR, "chat_*.json")).sort.each do |path|
    name = File.basename(path)

    it "parses #{name} into a text answer with token counts" do
      message = completion(name)

      message.role.should eq("assistant")
      message.content.to_s.should_not be_empty
      message.tool_calls.should be_empty
      message.tokens.input.not_nil!.should be > 0
      message.tokens.output.not_nil!.should be > 0
      message.finish_reason.should eq("stop")
    end
  end

  it "reads chat_1 exactly" do
    message = completion("chat_1.json")

    message.content.to_s.should contain("2 + 2 equals")
    message.content.to_s.should contain("**4**")
    message.tokens.input.should eq(53)
    message.tokens.output.should eq(63)
  end

  it "keeps chat_2's input tokens as Bedrock reports them, beside empty cache buckets" do
    message = completion("chat_2.json")

    message.tokens.input.should eq(2690)
    message.tokens.output.should eq(154)
    message.tokens.cache_read.should eq(0)
    message.tokens.cache_write.should eq(0)
  end
end
