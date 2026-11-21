# ported from spec/ruby_llm/providers/xai/images_spec.rb @ ruby_llm 2.2.3.

require "../../spec_helper"
require "../../support/xai_provider"

private def png : String
  XAISpec.fixture("ruby.png")
end

private def wrap(source) : Array(CrystalLLM::Attachment)
  CrystalLLM::Attachment.wrap(source)
end

private def render(prompt : String, *, model : String, size : String?, with attachments = nil,
                   provider_options = XAISpec::Payload.new) : XAISpec::Payload
  XAISpec.responses.render_image_payload(prompt, model: model, size: size, with: attachments,
    provider_options: provider_options).as(XAISpec::Payload)
end

private def images(usage : String) : Array(CrystalLLM::Image)
  body = %({"data": [{"url": "https://x.test/1.png"}, {"url": "https://x.test/2.png"}], "usage": #{usage}})
  XAISpec.responses.images(OpenAISpec.response(JSON.parse(body)), model: "grok-imagine-image")
end

describe CrystalLLM::Providers::XAI::Images do
  describe "#render_image_payload" do
    it "sends an explicit size for xAI to judge" do
      render("a cute cat", model: "grok-imagine-image", size: "1024x1024").should eq(
        XAISpec.json(%({"model": "grok-imagine-image", "prompt": "a cute cat", "size": "1024x1024"})))
    end

    it "merges provider options" do
      render("a cute cat", model: "grok-imagine-image", size: nil,
        provider_options: XAISpec.json(%({"n": 2})))["n"].should eq(2)
    end

    it "renders reference images as typed data URIs for the edits endpoint" do
      payload = render("combine the logos", model: "grok-imagine-image-2.0", size: nil, with: wrap(png))

      payload["images"].size.should eq(1)
      payload["images"][0]["type"].should eq("image_url")
      payload["images"][0]["url"].as_s.should start_with("data:image/png;base64,")
    end

    it "renders a reference image given as an attachment" do
      attachment = CrystalLLM::Attachment.new(IO::Memory.new(File.read(png)), filename: "logo.png")
      payload = render("combine the logos", model: "grok-imagine-image-2.0", size: nil, with: wrap(attachment))

      payload["images"][0]["url"].as_s.should start_with("data:image/png;base64,")
    end

    it "passes remote reference images through as URLs" do
      payload = render("combine the logos", model: "grok-imagine-image-2.0", size: nil,
        with: wrap("https://example.com/logo.png"))

      payload["images"].should eq(JSON.parse(%([{"type": "image_url", "url": "https://example.com/logo.png"}])))
    end

    it "sends a reference image given as a bare IO" do
      payload = render("combine the logos", model: "grok-imagine-image-2.0", size: nil,
        with: wrap(IO::Memory.new(File.read(png))))

      payload["images"].size.should eq(1)
      payload["images"][0]["url"].as_s.should start_with("data:image/png;base64,")
    end

    it "references an uploaded image by its file id, and keeps the count" do
      file = CrystalLLM::UploadedFile.new(id: "file_logo", provider: :xai, filename: "logo.png", mime_type: "image/png")
      payload = render("combine the logos", model: "grok-imagine-image-2.0", size: nil, with: wrap(file))
      counted = XAISpec.responses.render_image_payload("a cat", model: "grok-imagine-image", size: nil, count: 3)

      payload["images"].should eq(JSON.parse(%([{"type": "image_url", "url": "file_logo"}])))
      counted.as(XAISpec::Payload)["n"].should eq(3)
    end

    it "rejects a reference that is not an image" do
      expect_raises(CrystalLLM::UnsupportedAttachmentError) do
        render("combine", model: "grok-imagine-image-2.0", size: nil,
          with: wrap(CrystalLLM::Attachment.new(IO::Memory.new("docx"), filename: "notes.docx")))
      end
    end
  end

  describe "#images_url" do
    it "targets the edits endpoint when reference images are given" do
      XAISpec.responses.images_url(with: wrap(png)).should eq("images/edits")
      XAISpec.responses.images_url.should eq("images/generations")
    end
  end

  describe "#validate_paint_inputs!" do
    it "rejects masks with a clear error" do
      expect_raises(CrystalLLM::Error, /mask/) do
        XAISpec.responses.validate_paint(with: wrap(png), mask: wrap(png).first)
      end
    end
  end

  describe "#parse_image_responses" do
    it "reports the cost xAI charged, on the first image only" do
      first, second = images(%({"cost_in_usd_ticks": 200000000}))

      first.tokens.reported_cost.not_nil!.should be_close(0.02, 1e-9)
      second.tokens.reported_cost.should be_nil
    end

    it "leaves the cost unknown when xAI reports none" do
      images("null").first.tokens.reported_cost.should be_nil
    end

    it "raises on a response without images" do
      expect_raises(CrystalLLM::Error, "Unexpected response format from xAI image API") do
        XAISpec.responses.images(OpenAISpec.response(JSON.parse(%({"data": []}))), model: "grok-imagine-image")
      end
    end
  end

  it "paints and edits through the provider" do
    generated = %({"data": [{"b64_json": "aW1n", "mime_type": "image/jpeg"}], "usage": {"cost_in_usd_ticks": 700000000}})

    XAISpec.with_server(FakeLLM.json(generated)) do |provider, requests|
      painted = provider.paint("a cat", model: XAISpec.model("grok-imagine-image"), size: nil)
      edited = provider.paint("a hat", model: XAISpec.model("grok-imagine-image"), size: nil,
        with: "https://example.com/cat.png")

      painted.as(CrystalLLM::Image).mime_type.should eq("image/jpeg")
      painted.as(CrystalLLM::Image).tokens.reported_cost.not_nil!.should be_close(0.07, 1e-9)
      edited.should be_a(CrystalLLM::Image)
      requests.map(&.resource).should eq(%w[/v1/images/generations /v1/images/edits])
      JSON.parse(requests[1].body)["images"].should eq(
        JSON.parse(%([{"type": "image_url", "url": "https://example.com/cat.png"}])))
    end
  end
end
