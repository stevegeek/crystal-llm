# ported from spec/ruby_llm/providers/openrouter/embeddings_spec.rb @ ruby_llm 2.2.3.
# The media examples use in-memory files named like ruby_llm's fixtures.

require "../../spec_helper"
require "../../support/openrouter_provider"

private MODEL = "google/gemini-embedding-2-preview"

private def render(text : CrystalLLM::Protocol::EmbeddingInput, **options) : OpenRouterSpec::Payload
  OpenRouterSpec.protocol.render_embedding_payload(text, **options, model: MODEL, dimensions: nil)
end

private def image : CrystalLLM::Attachment
  CrystalLLM::Attachment.new("https://example.com/logo.png")
end

private def media(name : String) : CrystalLLM::Attachment
  CrystalLLM::Attachment.new(IO::Memory.new("#{name} bytes"), filename: name)
end

describe CrystalLLM::Providers::OpenRouter::Embeddings do
  it "embeds text and an image as one input" do
    render("The Ruby logo", with: [image]).should eq(OpenRouterSpec.json(%({"model": #{MODEL.to_json},
      "input": [{"content": [{"type": "text", "text": "The Ruby logo"},
                             {"type": "image_url", "image_url": {"url": "https://example.com/logo.png"}}]}]})))
  end

  it "embeds an image without text" do
    render(nil, with: [image])["input"].should eq(JSON.parse(
      %([{"content": [{"type": "image_url", "image_url": {"url": "https://example.com/logo.png"}}]}])))
  end

  it "leaves image detail out of embedding inputs" do
    attachment = CrystalLLM::Attachment.new("https://example.com/logo.png", resolution: :high)

    render(nil, with: [attachment])["input"].dig(0, "content", 0).should eq(JSON.parse(
      %({"type": "image_url", "image_url": {"url": "https://example.com/logo.png"}})))
  end

  it "encodes local images" do
    part = render(nil, with: [OpenRouterSpec.fixture("ruby.png")])["input"].dig(0, "content", 0)

    part.dig("image_url", "url").as_s.should start_with("data:image/png;base64,")
  end

  it "preserves batched text inputs and maps the task type" do
    render(%w[Ruby Rails], task_type: "search_document").should eq(OpenRouterSpec.json(
      %({"model": #{MODEL.to_json}, "input": ["Ruby", "Rails"], "input_type": "search_document"})))
  end

  {"sample.pdf" => "input_file", "ruby.mp4" => "input_video", "ruby.wav" => "input_audio"}.each do |filename, type|
    it "renders #{type} using the embedding media format" do
      attachment = media(filename)

      render(nil, with: [attachment])["input"].should eq(JSON.parse(%([{"content": [{"type": #{type.to_json},
        #{type.to_json}: {"data": #{attachment.for_llm.to_json}, "format": #{attachment.format.to_json}}}]}])))
    end
  end

  it "rejects provider-managed references without inline content" do
    file = CrystalLLM::UploadedFile.new(id: "file_123", filename: "report.pdf", mime_type: "application/pdf")

    expect_raises(CrystalLLM::UnsupportedAttachmentError) do
      render(nil, with: CrystalLLM::Attachment.wrap(file))
    end
  end

  it "sends other files as the chat media renders them, without documents or audio" do
    text = CrystalLLM::Attachment.new(IO::Memory.new("plain words"), filename: "notes.txt")

    render(nil, with: [text])["input"].dig(0, "content", 0, "type").should eq("text")
    expect_raises(CrystalLLM::UnsupportedAttachmentError) { render(nil, with: [media("proposal.docx")]) }
  end

  it "allows provider options to override rendered fields" do
    render("Ruby", task_type: "search_document",
      provider_options: OpenRouterSpec.json(%({"input_type": "search_query", "dimensions": 256}))).should eq(
      OpenRouterSpec.json(%({"model": #{MODEL.to_json}, "input": "Ruby", "input_type": "search_query",
                             "dimensions": 256})))
  end

  it "rejects ambiguous attachment and multiple-text combinations" do
    expect_raises(ArgumentError, /one text at a time/) { render(%w[Ruby Rails], with: [image]) }
  end

  it "takes a task type but no title" do
    dialect = OpenRouterSpec.protocol

    dialect.rejected_options("embed").should eq(["title"])
    dialect.rejected_options("paint").should eq(["count"])
    dialect.rejected_options("upload").should be_empty
    dialect.embedding_media?.should be_true
  end

  it "accepts attachments through the provider and returns one vector" do
    reply = FakeLLM.json(%({"data": [{"embedding": [0.1, 0.2]}], "usage": {"prompt_tokens": 12, "cost": 0.0001}}))

    OpenRouterSpec.with_server(reply) do |provider, requests|
      result = provider.embed("The Ruby logo", model: OpenRouterSpec.model(MODEL), dimensions: nil, with: image)

      requests.size.should eq(1)
      requests.first.resource.should eq("/api/v1/embeddings")
      JSON.parse(requests.first.body).should eq(JSON.parse(%({"model": #{MODEL.to_json},
        "input": [{"content": [{"type": "text", "text": "The Ruby logo"},
                               {"type": "image_url", "image_url": {"url": "https://example.com/logo.png"}}]}]})))
      result.vectors.should eq([0.1, 0.2])
      result.tokens.input.should eq(12)
      result.cost.total.should eq(0.0001)
    end
  end
end
