# ported from spec/ruby_llm/providers/openrouter/images_spec.rb @ ruby_llm 2.3.0.

require "../../spec_helper"
require "../../support/openrouter_provider"

private MODEL = "google/gemini-2.5-flash-image"

private def protocol : OpenRouterSpec::Protocol
  OpenRouterSpec.protocol
end

private def render(prompt : String, **options) : JSON::Any
  JSON::Any.new(protocol.render_image_payload(prompt, **options, model: MODEL).as(OpenRouterSpec::Payload))
end

private RESPONSE = %({"created": 0, "data": [{"b64_json": "/9j/4AAQSkZJRg==", "media_type": "image/jpeg"}],
  "usage": {"prompt_tokens": 7, "completion_tokens": 1120, "total_tokens": 1127, "cost": 0.0336,
            "is_byok": false, "cost_details": {"upstream_inference_cost": 0.0336}}})

describe CrystalLLM::Providers::OpenRouter::Images do
  describe "#images_url" do
    it "returns the unified images endpoint" do
      protocol.images_url.should eq("images")
      protocol.images_url(with: [OpenRouterSpec.fixture("ruby.png")]).should eq("images")
    end
  end

  describe "#render_image_payload" do
    it "renders a generation payload" do
      render("a cute cat", size: nil).should eq(JSON.parse(%({"model": #{MODEL.to_json}, "prompt": "a cute cat"})))
    end

    it "sends a ratio as aspect_ratio and any other size as size" do
      sized = ->(size : String) { render("a cat", size: size).as_h.select("aspect_ratio", "size") }

      sized.call("16:9").should eq(OpenRouterSpec.json(%({"aspect_ratio": "16:9"})))
      sized.call("auto").should eq(OpenRouterSpec.json(%({"aspect_ratio": "auto"})))
      sized.call(" 2K ").should eq(OpenRouterSpec.json(%({"size": "2K"})))
      sized.call("2048x2048").should eq(OpenRouterSpec.json(%({"size": "2048x2048"})))
    end

    it "merges provider options" do
      payload = render("a cute cat", size: nil, provider_options: OpenRouterSpec.json(%({"aspect_ratio": "16:9"})))

      payload["aspect_ratio"].should eq("16:9")
    end

    it "sends reference images as input_references" do
      payload = render("make it green", size: nil, with: [OpenRouterSpec.fixture("ruby.png")])

      reference = payload["input_references"][0]
      reference["type"].should eq("image_url")
      reference["image_url"]["url"].as_s.should start_with("data:image/png;base64,")
    end

    it "passes reference URLs through untouched" do
      payload = render("make it green", size: nil, with: CrystalLLM::Attachment.wrap("https://example.com/logo.png"))

      payload["input_references"].should eq(JSON.parse(
        %([{"type": "image_url", "image_url": {"url": "https://example.com/logo.png"}}])))
    end

    it "rejects non-image references" do
      audio = CrystalLLM::Attachment.new(IO::Memory.new("wav bytes"), filename: "ruby.wav")

      expect_raises(CrystalLLM::UnsupportedAttachmentError, /audio\/(x-)?wav/) do
        render("make it green", size: nil, with: [audio])
      end
    end
  end

  describe "#validate_paint_inputs!" do
    it "allows reference images" do
      protocol.validate_paint(with: [OpenRouterSpec.fixture("ruby.png")], mask: nil).should be_nil
    end

    it "rejects masks" do
      expect_raises(CrystalLLM::UnsupportedAttachmentError, /image mask/) do
        protocol.validate_paint(with: [OpenRouterSpec.fixture("ruby.png")], mask: OpenRouterSpec.fixture("ruby.png"))
      end
    end
  end

  describe "#parse_image_response" do
    it "parses the image and its usage" do
      image = protocol.parse_image_response(OpenAISpec.response(JSON.parse(RESPONSE)), model: MODEL).not_nil!

      image.base64?.should be_true
      image.data.should eq("/9j/4AAQSkZJRg==")
      image.mime_type.should eq("image/jpeg")
      image.model.should eq(MODEL)
      image.tokens.input.should eq(7)
      image.tokens.output.should eq(1120)
      image.tokens.reported_cost.should eq(0.0336)
      image.cost.total.should eq(0.0336)
    end

    it "defaults the MIME type when the provider omits it" do
      body = JSON.parse(RESPONSE)
      body["data"][0].as_h.delete("media_type")

      protocol.parse_image_response(OpenAISpec.response(body), model: MODEL).not_nil!.mime_type.should eq("image/png")
    end

    it "raises an error when no image data is returned" do
      expect_raises(CrystalLLM::Error, /Unexpected response format/) do
        protocol.parse_image_response(OpenAISpec.response(JSON.parse(%({"data": []}))), model: MODEL)
      end
    end
  end

  describe "#paint" do
    it "posts to the images endpoint and returns the one image with its cost" do
      OpenRouterSpec.with_server(FakeLLM.json(RESPONSE)) do |provider, requests|
        image = provider.paint("a cute cat", model: OpenRouterSpec.model(MODEL), size: "16:9")

        image.as(CrystalLLM::Image).cost.total.should eq(0.0336)
        requests.first.resource.should eq("/api/v1/images")
        JSON.parse(requests.first.body).should eq(JSON.parse(
          %({"model": #{MODEL.to_json}, "prompt": "a cute cat", "aspect_ratio": "16:9"})))
      end
    end
  end
end
