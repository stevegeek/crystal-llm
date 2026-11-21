# ported from spec/ruby_llm/protocols/chat_completions/images_spec.rb @ ruby_llm 2.2.3.
# `Protocol#paint` wraps `with:` into Attachments before the seams see it, so
# the examples hand the seams what `Attachment.wrap` makes of each source.

require "../../spec_helper"
require "../../support/openai_provider"

private alias Images = CrystalLLM::Protocols::ChatCompletions::Images
private alias FilePart = CrystalLLM::Transport::Multipart::FilePart

private IMAGE_PATH = Path["#{__DIR__}/../../fixtures/ruby.png"]

private def protocol : CrystalLLM::Protocols::ChatCompletions
  OpenAISpec.chat_completions
end

private def wrap(source) : Array(CrystalLLM::Attachment)
  CrystalLLM::Attachment.wrap(source)
end

private def json_payload(body : CrystalLLM::Protocol::Body) : CrystalLLM::Protocol::Payload
  body.as(CrystalLLM::Protocol::Payload)
end

private def form(body : CrystalLLM::Protocol::Body) : CrystalLLM::Transport::Multipart::Form
  body.as(CrystalLLM::Transport::Multipart::Form)
end

private def image_response(body : String) : CrystalLLM::Transport::Response
  OpenAISpec.response(JSON.parse(body))
end

private TWO_IMAGES = %({"data": [{"b64_json": "first-image"}, {"b64_json": "second-image"}],
  "usage": {"input_tokens": 10, "output_tokens": 20}})

describe CrystalLLM::Protocols::ChatCompletions::Images do
  describe "#render_image_payload" do
    it "asks for one image by default" do
      payload = json_payload(protocol.render_image_payload("a cat", model: "gpt-image-1", size: "1024x1024"))

      payload.should eq(JSON.parse(
        %({"model": "gpt-image-1", "prompt": "a cat", "n": 1, "size": "1024x1024"})).as_h)
    end

    it "asks for as many images as requested" do
      payload = json_payload(protocol.render_image_payload("a cat", model: "gpt-image-1", size: "1024x1024",
        count: 4))

      payload["n"].should eq(4)
    end

    it "carries the count into edit requests" do
      payload = json_payload(protocol.render_image_payload("make it green", model: "gpt-image-1",
        size: "1024x1024", count: 2, with: wrap("https://example.com/logo.png")))

      payload["n"].should eq(2)
      payload["images"].should eq(JSON.parse(%([{"image_url": "https://example.com/logo.png"}])))
    end

    it "sends the size the caller asked for when editing" do
      %w[gpt-image-1 gpt-image-2 chatgpt-image-1].each do |model|
        payload = json_payload(protocol.render_image_payload("make it green", model: model, size: "1536x1024",
          with: wrap("https://example.com/logo.png")))

        payload["size"].should eq("1536x1024")
      end
    end

    it "references an image given as an attachment" do
      attachment = CrystalLLM::Attachment.new(IO::Memory.new(File.read(IMAGE_PATH)), filename: "logo.png")
      payload = json_payload(protocol.render_image_payload("make it green", model: "gpt-image-1", size: nil,
        with: [attachment]))

      payload["images"][0]["image_url"].as_s.should start_with("data:image/png;base64,")
    end

    it "references an uploaded file by its id, and a mask beside the images" do
      file = CrystalLLM::UploadedFile.new(id: "file_123", filename: "logo.png", mime_type: "image/png")
      mask = CrystalLLM::Attachment.new("https://example.com/mask.png")
      payload = json_payload(protocol.render_image_payload("make it green", model: "gpt-image-1", size: nil,
        with: wrap(file), mask: mask))

      payload["images"].should eq(JSON.parse(%([{"file_id": "file_123"}])))
      payload["mask"].should eq(JSON.parse(%({"image_url": "https://example.com/mask.png"})))
    end

    it "uploads an image given as an attachment" do
      attachment = CrystalLLM::Attachment.new(IO::Memory.new(File.read(IMAGE_PATH)), filename: "logo.png")
      payload = form(protocol.render_image_payload("make it green", model: "dall-e-2", size: nil,
        with: [attachment]))

      part = payload["image"].as(FilePart)
      String.new(part.read).should eq(File.read(IMAGE_PATH))
      part.content_type.should eq("image/png")
      part.original_filename.should eq("logo.png")
    end

    it "uploads several images as a list, and the mask" do
      payload = form(protocol.render_image_payload("make it green", model: "dall-e-2", size: nil,
        with: wrap([IMAGE_PATH, IMAGE_PATH]), mask: CrystalLLM::Attachment.new(IMAGE_PATH)))

      payload["image"].as(Array).size.should eq(2)
      payload["mask"].should be_a(FilePart)
    end

    it "refuses to upload what is not an image" do
      note = CrystalLLM::Attachment.new(IO::Memory.new("hello"), filename: "note.txt")

      expect_raises(CrystalLLM::UnsupportedAttachmentError, /text\/plain/) do
        protocol.render_image_payload("make it green", model: "dall-e-2", size: nil, with: [note])
      end
      expect_raises(CrystalLLM::UnsupportedAttachmentError, /text\/plain/) do
        protocol.render_image_payload("make it green", model: "gpt-image-1", size: nil, with: [note])
      end
    end

    it "sends no size when the caller chose none" do
      payload = json_payload(protocol.render_image_payload("make it green", model: "gpt-image-1", size: nil,
        with: wrap("https://example.com/logo.png")))

      payload.has_key?("size").should be_false
    end

    it "sends the size on a multipart edit" do
      payload = form(protocol.render_image_payload("make it green", model: "dall-e-2", size: "512x512",
        with: wrap(IMAGE_PATH), provider_options: JSON.parse(%({"quality": "high"})).as_h))

      payload["size"].should eq("512x512")
      payload["image"].should be_a(FilePart)
      payload["model"].should eq("dall-e-2")
      payload["prompt"].should eq("make it green")
      payload["n"].should eq(1)
      payload["quality"].should eq("high")
    end

    it "leaves the size out of a multipart edit that names none" do
      payload = form(protocol.render_image_payload("make it green", model: "dall-e-2", size: nil,
        with: wrap(IMAGE_PATH)))

      payload.has_key?("size").should be_false
    end

    it "sends an image given as a bare IO" do
      payload = json_payload(protocol.render_image_payload("make it green", model: "gpt-image-1", size: nil,
        with: wrap(IO::Memory.new(File.read(IMAGE_PATH)))))

      payload["images"].as_a.size.should eq(1)
      payload["images"][0]["image_url"].as_s.should start_with("data:image/png;base64,")
    end
  end

  describe "#images_url" do
    it "targets the edits endpoint for a bare IO without reading it" do
      image = IO::Memory.new("first\nsecond")

      protocol.images_url(with: wrap(image)).should eq("images/edits")
      image.pos.should eq(0)
    end

    it "targets the generations endpoint without references" do
      protocol.images_url.should eq("images/generations")
      protocol.images_url(with: [] of CrystalLLM::Attachment).should eq("images/generations")
      protocol.images_url(mask: CrystalLLM::Attachment.new(IMAGE_PATH)).should eq("images/edits")
    end
  end

  describe ".editing?" do
    it "tells an edit from a generation whatever the sources are" do
      Images.editing?(nil, nil).should be_false
      Images.editing?(" ", nil).should be_false
      Images.editing?(["", nil], nil).should be_false
      Images.editing?("logo.png", nil).should be_true
      Images.editing?(nil, "mask.png").should be_true
      Images.blank_attachment?(" ").should be_true
      Images.attachments?(["logo.png"]).should be_true
    end
  end

  describe "#parse_image_responses" do
    it "returns every image the request generated" do
      images = protocol.parse_image_responses(image_response(TWO_IMAGES), model: "gpt-image-1")

      images.map(&.data).should eq(%w[first-image second-image])
      images.map(&.model).should eq(%w[gpt-image-1 gpt-image-1])
    end

    it "bills the call once, on the first image" do
      images = protocol.parse_image_responses(image_response(TWO_IMAGES), model: "gpt-image-1")

      images.first.tokens.input.should eq(10)
      images.last.tokens.input.should be_nil
    end

    it "labels images with the output format the response reports" do
      images = protocol.parse_image_responses(
        image_response(%({"data": [{"b64_json": "first-image"}], "output_format": "webp"})), model: "gpt-image-1")

      images.map(&.mime_type).should eq(["image/webp"])
    end

    it "labels images as PNG when the response reports no output format" do
      images = protocol.parse_image_responses(image_response(TWO_IMAGES), model: "gpt-image-1")

      images.map(&.mime_type).should eq(%w[image/png image/png])
    end

    it "reads the URL and the revised prompt of a hosted image" do
      image = protocol.parse_image_response(image_response(
        %({"data": [{"url": "https://example.com/cat.png", "revised_prompt": "a tabby cat"}]})),
        model: "dall-e-3").not_nil!

      image.url.should eq("https://example.com/cat.png")
      image.revised_prompt.should eq("a tabby cat")
    end

    it "raises when the response carries no image" do
      expect_raises(CrystalLLM::Error, /Unexpected response format/) do
        protocol.parse_image_responses(image_response(%({"data": []})), model: "gpt-image-1")
      end
    end
  end

  describe "#paint" do
    it "posts a generation as JSON" do
      OpenAISpec.with_server(FakeLLM.json(%({"data": [{"b64_json": "aW1hZ2U="}]}))) do |provider, requests|
        image = provider.paint("a cat", model: OpenAISpec.model("gpt-image-1"), size: "1024x1024")

        image.as(CrystalLLM::Image).data.should eq("aW1hZ2U=")
        requests.first.resource.should eq("/v1/images/generations")
        requests.first.headers["Content-Type"].should start_with("application/json")
        JSON.parse(requests.first.body).should eq(JSON.parse(
          %({"model": "gpt-image-1", "prompt": "a cat", "n": 1, "size": "1024x1024"})))
      end
    end

    it "returns every image when several were asked for" do
      OpenAISpec.with_server(FakeLLM.json(TWO_IMAGES)) do |provider, _requests|
        images = provider.paint("a cat", model: OpenAISpec.model("gpt-image-1"), size: nil, count: 2)

        images.as(Array(CrystalLLM::Image)).size.should eq(2)
      end
    end

    it "posts an edit with uploads as a multipart form" do
      OpenAISpec.with_server(FakeLLM.json(%({"data": [{"b64_json": "aW1hZ2U="}]}))) do |provider, requests|
        provider.paint("make it green", model: OpenAISpec.model("dall-e-2"), size: "512x512", with: IMAGE_PATH)

        request = requests.first
        request.resource.should eq("/v1/images/edits")
        request.headers["Content-Type"].should start_with("multipart/form-data")
        request.body.should contain(%(name="prompt"))
        request.body.should contain("make it green")
        request.body.should contain(%(name="image"; filename="ruby.png"))
        request.body.should contain("Content-Type: image/png")
      end
    end

    it "requires an image for a mask" do
      OpenAISpec.with_server(FakeLLM.json(%({"data": []}))) do |provider, requests|
        expect_raises(ArgumentError, "with: is required when mask: is provided") do
          provider.paint("make it green", model: OpenAISpec.model("dall-e-2"), size: nil, mask: IMAGE_PATH)
        end
        requests.should be_empty
      end
    end
  end
end
