# ported from spec/ruby_llm/providers/openrouter/media_spec.rb @ ruby_llm 2.2.3.

require "../../spec_helper"
require "../../support/openrouter_provider"

describe CrystalLLM::Providers::OpenRouter::Media do
  it "formats video attachments as video_url parts" do
    message = OpenAISpec.user("what happens here?", attachments: "https://example.com/clip.mp4")

    payload = OpenRouterSpec.provider.render([message], tools: OpenAISpec.tools, temperature: nil,
      model: OpenRouterSpec.model)

    part = payload["messages"][0]["content"].as_a.find! { |candidate| candidate["type"] == "video_url" }
    part.should eq(JSON.parse(%({"type": "video_url", "video_url": {"url": "https://example.com/clip.mp4"}})))
  end

  it "takes videos beside what Chat Completions takes" do
    video = CrystalLLM::Attachment.new("https://example.com/clip.mp4")
    docx = CrystalLLM::Attachment.new(IO::Memory.new("docx bytes"), filename: "proposal.docx")

    CrystalLLM::Providers::OpenRouter::Media.supported_attachment?(video).should be_true
    OpenRouterSpec.protocol.supported_attachment?(video).should be_true
    OpenRouterSpec.protocol.supported_attachment?(OpenRouterSpec.fixture("ruby.png")).should be_true
    OpenRouterSpec.protocol.supported_attachment?(docx).should be_false
  end

  it "maps original resolution to high image detail" do
    image = CrystalLLM::Attachment.new(Path[OpenRouterSpec::FIXTURES, "ruby.png"], resolution: :original)
    message = OpenAISpec.user("Read the small print", attachments: [image])

    formatted = OpenRouterSpec.protocol.messages([message])

    formatted.dig(0, "content", 1, "image_url", "detail").should eq("high")
  end
end
