# ported from spec/ruby_llm/providers/gpustack/embeddings_spec.rb @ ruby_llm 2.2.3
require "../../spec_helper"
require "../../support/compatible_providers"

private IMAGE_PART = %({"type": "image_url", "image_url": {"url": "data:image/png;base64,cG5nIGJ5dGVz", "detail": "auto"}})

private def image : CrystalLLM::Attachment
  CrystalLLM::Attachment.new(IO::Memory.new("png bytes"), filename: "logo.png")
end

private def render(text, attachments = [] of CrystalLLM::Attachment, provider_options : String = "{}") : JSON::Any
  JSON::Any.new(GPUStackSpec.protocol.render_embedding_payload(text, model: GPUStackSpec::MODEL, dimensions: 256,
    with: attachments, provider_options: json_hash(provider_options)))
end

describe CrystalLLM::Providers::GPUStack::Embeddings do
  it "embeds text and an image through the messages request format" do
    render("The Ruby logo", [image]).should eq(JSON.parse(%({"model": "qwen3", "dimensions": 256,
      "messages": [{"role": "user", "content": [{"type": "text", "text": "The Ruby logo"}, #{IMAGE_PART}]}]})))
  end

  it "embeds an image without text" do
    render(nil, [image]).should eq(JSON.parse(
      %({"model": "qwen3", "dimensions": 256, "messages": [{"role": "user", "content": [#{IMAGE_PART}]}]})))
  end

  it "preserves text batches and provider options" do
    render(%w[Ruby Rails], provider_options: %({"dimensions": 128, "encoding_format": "float"})).should eq(
      JSON.parse(%({"model": "qwen3", "input": ["Ruby", "Rails"], "dimensions": 128, "encoding_format": "float"})))
  end

  it "rejects ambiguous attachment and multiple-text combinations" do
    expect_raises(ArgumentError, /one text at a time/) { render(%w[Ruby Rails], [image]) }
  end

  it "rejects attachments the backend cannot render" do
    document = CrystalLLM::Attachment.new(IO::Memory.new("docx bytes"), filename: "report.docx")

    expect_raises(CrystalLLM::UnsupportedAttachmentError) { render("The report", [document]) }
  end

  it "accepts image attachments through the public API and returns one vector" do
    reply = FakeLLM.json({data: [{embedding: [0.1, 0.2]}], usage: {prompt_tokens: 12}})
    CompatSpec.with_server(reply) do |base, requests|
      GPUStackSpec.configure("#{base}/v1")

      result = CrystalLLM.embed(nil, model: GPUStackSpec::MODEL, provider: :gpustack, with: image,
        assume_model_exists: true)

      requests.size.should eq(1)
      requests.first.resource.should eq("/v1/embeddings")
      CompatSpec.body(requests.first).should eq(JSON.parse(
        %({"model": "qwen3", "messages": [{"role": "user", "content": [#{IMAGE_PART}]}]})))
      result.vectors.should eq([0.1, 0.2])
      result.tokens.input.should eq(12)
    end
  end
end
