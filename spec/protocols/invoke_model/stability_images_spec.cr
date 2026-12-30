# ported from spec/ruby_llm/protocols/invoke_model/stability_images_spec.rb @ ruby_llm 2.3.0
#
# Not ported:
# - "rejects image generation on unsupported models before invoking them":
#   covered by spec/providers/bedrock_spec.cr ("routes images, reranking, ...").
# - "rejects missing or multiple source images and resizing during edits":
#   covered by spec/protocols/invoke_model_spec.cr (StabilityImages).
# - "rejects non-image attachments and image references on text-only models":
#   covered by spec/protocols/invoke_model_spec.cr (StabilityImages).
# - "returns typed image bytes and detects their actual MIME type": covered by
#   spec/protocols/invoke_model_spec.cr ("signs image invocations, ...").
# - "generates an image with Bedrock Stable Diffusion": live-only.
# - "inpaints a local image through a Bedrock inference profile": live-only.
#
# The chat and embedding routing half of the first example is covered by
# spec/providers/bedrock_spec.cr; only the image routing is checked here.
# The signed invocation goes to a local server; ruby_llm stubs it.
require "../../spec_helper"
require "../../support/bedrock_provider"

private IMAGE_MODEL = "stability.sd3-5-large-v1:0"
private EDIT_MODEL  = "us.stability.stable-image-inpaint-v1:0"
private PNG         = File.read(File.expand_path("../../fixtures/ruby.png", __DIR__))

private def png : CrystalLLM::Attachment
  CrystalLLM::Attachment.new(IO::Memory.new(PNG), filename: "ruby.png")
end

private def stability_config(api_base : String? = nil) : CrystalLLM::Configuration
  BedrockSpec.config(api_base, region: "us-west-2", api_key: "test", secret_key: "test")
end

private def stability(provider = BedrockSpec.provider(stability_config)) : CrystalLLM::Protocols::InvokeModel::StabilityImages
  CrystalLLM::Protocols::InvokeModel::StabilityImages.new(provider, BedrockSpec.model(IMAGE_MODEL))
end

private def render(prompt = "A blue teapot", *, model : String = IMAGE_MODEL, size : String? = nil,
                   with attachments : Array(CrystalLLM::Attachment)? = nil, mask : CrystalLLM::Attachment? = nil,
                   provider_options : String = "{}") : CrystalLLM::Protocol::Payload
  stability.render_image_payload(prompt, model: model, size: size, with: attachments, mask: mask,
    provider_options: BedrockSpec.h(provider_options)).as(CrystalLLM::Protocol::Payload)
end

describe CrystalLLM::Protocols::InvokeModel::StabilityImages do
  it "selects the image protocol for generation and inpainting models" do
    provider = BedrockSpec.provider(stability_config)
    paint = CrystalLLM::Provider::Request.new(operation: "paint")

    provider.protocol_for(BedrockSpec.model(IMAGE_MODEL), paint)
      .should eq(CrystalLLM::Protocols::InvokeModel::StabilityImages)
    provider.protocol_for(BedrockSpec.model(EDIT_MODEL), paint)
      .should eq(CrystalLLM::Protocols::InvokeModel::StabilityImages)
  end

  it "renders prompt, aspect ratio, and provider generation options" do
    render(size: "1536x1024", provider_options: %({"seed": 42, "output_format": "jpeg"}))
      .should eq(BedrockSpec.h(%({"prompt": "A blue teapot", "aspect_ratio": "3:2", "seed": 42, "output_format": "jpeg"})))
    render(size: "16:9")["aspect_ratio"].should eq("16:9")
    render(size: "21:9")["aspect_ratio"].should eq("21:9")
    render(size: "900x2100")["aspect_ratio"].should eq("9:21")
    render.should eq(BedrockSpec.h(%({"prompt": "A blue teapot"})))
  end

  it "rejects invalid and unsupported aspect ratios" do
    %w[large 0x1024 100x300].each do |size|
      expect_raises(ArgumentError) { render(size: size) }
    end
  end

  it "encodes one source image and allows the generation strength to be configured" do
    payload = render(with: [png], provider_options: %({"strength": 0.7}))

    payload["image"].should eq(png.encoded)
    payload["mode"].should eq("image-to-image")
    payload["strength"].should eq(0.7)
    payload.has_key?("aspect_ratio").should be_false
  end

  it "maps a source image and mask to the inpaint request without a generation mode" do
    payload = render(model: EDIT_MODEL, with: [png], mask: png, provider_options: %({"grow_mask": 3}))

    payload.should eq(BedrockSpec.h({prompt: "A blue teapot", image: png.encoded, mask: png.encoded, grow_mask: 3}.to_json))
    render(model: EDIT_MODEL, with: [png]).has_key?("mask").should be_false
  end

  it "reports filtered or empty image responses as provider errors" do
    filtered = CrystalLLM::Transport::Response.new(status: 200, body: BedrockSpec.j(%({"finish_reasons": ["Filter reason: prompt"]})))
    empty = CrystalLLM::Transport::Response.new(status: 200, body: BedrockSpec.j(%({"images": [""]})))

    error = expect_raises(CrystalLLM::Error, /Filter reason: prompt/) do
      stability.parse_image_responses(filtered, model: IMAGE_MODEL)
    end
    error.response.should be(filtered)
    expect_raises(CrystalLLM::Error, /no images/) { stability.parse_image_responses(empty, model: IMAGE_MODEL) }
  end

  it "signs image invocations and propagates configuration to the result" do
    handler = BedrockSpec.json_handler({images: [Base64.strict_encode(PNG)]}.to_json)
    BedrockSpec.with_server(handler) do |base, requests|
      provider = BedrockSpec.provider(stability_config(base))
      result = stability(provider).paint("A blue teapot", model: IMAGE_MODEL, size: nil,
        provider_options: BedrockSpec.h(%({"output_format": "webp"}))).as(CrystalLLM::Image)

      requests.size.should eq(1)
      requests.first.resource.should eq("/model/#{IMAGE_MODEL}/invoke")
      JSON.parse(requests.first.body).should eq(BedrockSpec.j(%({"prompt": "A blue teapot", "output_format": "webp"})))
      requests.first.headers["Authorization"].should match(%r{Credential=test/\d{8}/us-west-2/bedrock/aws4_request})
      result.mime_type.should eq("image/png")
      result.config.should be(provider.config)
    end
  end
end
