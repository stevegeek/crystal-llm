# ported from spec/ruby_llm/protocols/gemini/images_spec.rb and the Gemini failure examples of
# image_spec.rb @ ruby_llm 2.3.0.

require "../../spec_helper"
require "../../support/gemini_provider"
require "../../../src/crystal_llm/providers/vertexai"

# Reads the private helpers the examples check on their own.
private class ImagesSpecProtocol < CrystalLLM::Protocols::Gemini
  def validate_paint(*, with attachments : Array(CrystalLLM::Attachment)?, mask : CrystalLLM::Attachment?) : Nil
    validate_paint_inputs!(with: attachments, mask: mask)
  end

  def output_token_details(data : JSON::Any) : Hash(String, Int64)?
    gemini_image_output_token_details(data)
  end

  def image_parts(data : JSON::Any) : Array(JSON::Any)
    gemini_image_parts(data)
  end
end

private alias Payload = GeminiSpec::Payload

# Keeps every usage entry it is given.
private class Ledger < CrystalLLM::Accounting::Usage::Ledger
  getter entries = [] of CrystalLLM::Accounting::Usage::Entry

  def record(entry : CrystalLLM::Accounting::Usage::Entry) : Nil
    @entries << entry
  end
end

private IMAGEN = "imagen-4.0-generate-001"
private FLASH  = "gemini-2.5-flash-image"

private def protocol(model : String? = nil) : ImagesSpecProtocol
  ImagesSpecProtocol.new(GeminiSpec.provider, model.try { |id| GeminiSpec.model(id) })
end

private def json(text : String) : JSON::Any
  JSON.parse(text)
end

# The error raised for a Gemini image response of *body*.
private def missing_image(body : String, protocol : ImagesSpecProtocol = protocol()) : CrystalLLM::Error
  expect_raises(CrystalLLM::Error) { protocol.parse_image_response(response(body), model: FLASH) }
end

private def response(body : String) : CrystalLLM::Transport::Response
  GeminiSpec.response(json(body))
end

private def image_path : String
  File.join(__DIR__, "../../fixtures/ruby.png")
end

private def png : Array(CrystalLLM::Attachment)
  CrystalLLM::Attachment.wrap(image_path)
end

private def wav : Array(CrystalLLM::Attachment)
  [CrystalLLM::Attachment.new(IO::Memory.new("RIFF"), filename: "ruby.wav")]
end

# The payload *protocol* renders for *prompt*, as JSON.
private def render(protocol : CrystalLLM::Protocol, prompt : String, *, model : String, size : String?,
                   count : Int32? = nil, with attachments : Array(CrystalLLM::Attachment)? = nil,
                   provider_options : Payload = Payload.new) : JSON::Any
  JSON::Any.new(protocol.render_image_payload(prompt, model: model, size: size, count: count, with: attachments,
    provider_options: provider_options).as(Payload))
end

private def parts(*content : String) : Array(String?)
  data = json(%({"candidates": [{"content": {"parts": [#{content.join(", ")}]}}]}))
  protocol.image_parts(data).map { |part| part["data"]?.try(&.as_s?) }
end

private IMAGE_PART  = %({"inlineData": {"mimeType": "image/png", "data": "one"}})
private SECOND_PART = %({"inlineData": {"mimeType": "image/jpeg", "data": "two"}})

describe CrystalLLM::Protocols::Gemini::Images do
  describe "#render_image_payload" do
    it "keeps Imagen models on the image API" do
      protocol = protocol()
      payload = render(protocol, "a cat", model: IMAGEN, size: nil)

      protocol.images_url.should eq("models/imagen-4.0-generate-001:predict")
      payload.should eq(json(%({"instances": [{"prompt": "a cat"}], "parameters": {"sampleCount": 1}})))
    end

    it "uses generateContent for Gemini Nano Banana models" do
      protocol = protocol()
      payload = render(protocol, "a red ball", model: "gemini-nano-banana-2.1", size: nil)

      protocol.images_url.should eq("models/gemini-nano-banana-2.1:generateContent")
      payload.should eq(json(%({
        "contents": [{"role": "user", "parts": [{"text": "a red ball"}]}],
        "generationConfig": {"responseModalities": ["TEXT", "IMAGE"]}
      })))
    end

    it "reads the image a Gemini Nano Banana model returns" do
      body = %({
        "candidates": [{
          "content": {
            "parts": [
              {"text": "Here is an image of a red ball on a grassy field:", "thoughtSignature": "c2ln"},
              {"inlineData": {"mimeType": "image/jpeg", "data": "aW1hZ2U="}, "thoughtSignature": "c2ln"}
            ],
            "role": "model"
          },
          "finishReason": "STOP",
          "index": 0
        }],
        "usageMetadata": {
          "promptTokenCount": 4, "candidatesTokenCount": 1336, "totalTokenCount": 1786,
          "promptTokensDetails": [{"modality": "TEXT", "tokenCount": 4}],
          "candidatesTokensDetails": [{"modality": "IMAGE", "tokenCount": 1120}],
          "thoughtsTokenCount": 446, "serviceTier": "standard"
        },
        "modelVersion": "gemini-nano-banana-2.1",
        "responseId": "PPXtaoegD6y4vdIPg-rjsAg"
      })

      image = protocol.parse_image_response(response(body), model: "gemini-nano-banana-2.1").not_nil!

      image.mime_type.should eq("image/jpeg")
      image.model.should eq("gemini-nano-banana-2.1")
      String.new(image.to_blob).should eq("image")
    end

    it "turns size into the Imagen aspect ratio" do
      payload = render(protocol, "a cat", model: IMAGEN, size: "1536x864")

      payload.dig("parameters", "aspectRatio").should eq("16:9")
    end

    it "raises for a size Imagen has no field for" do
      expect_raises(ArgumentError, /Imagen takes an aspect ratio/) do
        render(protocol, "a cat", model: IMAGEN, size: "2k")
      end
    end

    it "asks Imagen for several samples in one request" do
      payload = render(protocol, "a cat", model: IMAGEN, size: "1024x1024", count: 4)

      payload.dig("parameters", "sampleCount").should eq(4)
    end

    it "asks Gemini image models for several candidates in one request" do
      payload = render(protocol, "a cat", model: FLASH, size: "1024x1024", count: 3)

      payload.dig("generationConfig", "candidateCount").should eq(3)
    end

    it "uses generateContent for Gemini image models" do
      protocol = protocol()
      payload = render(protocol, "a cat", model: FLASH, size: nil)

      protocol.images_url.should eq("models/gemini-2.5-flash-image:generateContent")
      payload.should eq(json(%({
        "contents": [{"role": "user", "parts": [{"text": "a cat"}]}],
        "generationConfig": {"responseModalities": ["TEXT", "IMAGE"]}
      })))
    end

    it "reduces pixel dimensions to the aspect ratio Gemini takes" do
      {
        "1024x1024" => "1:1",
        "1536x1024" => "3:2",
        "1024x1536" => "2:3",
        "1920x1080" => "16:9",
      }.each do |size, ratio|
        payload = render(protocol, "a cat", model: FLASH, size: size)

        payload.dig("generationConfig", "imageConfig").should eq(json(%({"aspectRatio": "#{ratio}"})))
      end
    end

    it "passes an aspect ratio or a resolution through untouched" do
      payload = render(protocol, "a cat", model: "gemini-3-pro-image", size: "21:9")
      payload.dig("generationConfig", "imageConfig").should eq(json(%({"aspectRatio": "21:9"})))

      payload = render(protocol, "a cat", model: "gemini-3-pro-image", size: "2k")
      payload.dig("generationConfig", "imageConfig").should eq(json(%({"imageSize": "2K"})))
    end

    it "refuses a size it cannot express instead of dropping it" do
      expect_raises(ArgumentError, /Gemini cannot generate an image of size "large"/) do
        render(protocol, "a cat", model: FLASH, size: "large")
      end
    end

    it "sends no image config when the caller chose no size" do
      payload = render(protocol, "a cat", model: FLASH, size: nil)

      payload["generationConfig"].as_h.has_key?("imageConfig").should be_false
    end

    it "uses generateContent for Nano Banana aliases" do
      protocol = protocol()
      render(protocol, "a cat", model: "nano-banana-pro", size: "1024x1024")

      protocol.images_url.should eq("models/nano-banana-pro:generateContent")
    end

    it "lets provider_options express Gemini-specific output options" do
      options = json(%({"generationConfig": {
        "responseModalities": ["IMAGE"],
        "candidateCount": 1,
        "imageConfig": {"aspectRatio": "16:9", "imageSize": "4K"}
      }})).as_h

      payload = render(protocol, "a cat", model: FLASH, size: "1024x1024", provider_options: options)

      payload["generationConfig"].should eq(json(%({
        "responseModalities": ["IMAGE"],
        "candidateCount": 1,
        "imageConfig": {"aspectRatio": "16:9", "imageSize": "4K"}
      })))
    end

    it "formats image references for Gemini image models" do
      payload = render(protocol, "edit this", model: FLASH, size: "1024x1024", with: png)
      image_part = payload.dig("contents", 0, "parts", 1)

      image_part.dig("inline_data", "mime_type").should eq("image/png")
      image_part.dig("inline_data", "data").as_s.should_not be_empty
    end

    it "rejects non-image references for Gemini image models" do
      expect_raises(CrystalLLM::UnsupportedAttachmentError, /Unsupported attachment type: audio\/wav/) do
        render(protocol, "edit this", model: FLASH, size: "1024x1024", with: wav)
      end
    end

    # Additions: the other spellings of a size, and sizes that reduce to no
    # ratio.
    it "reads WxH with a multiplication sign, spaces, or an upper-case X" do
      ["1920×1080", "1920 x 1080", "1920X1080"].each do |size|
        render(protocol, "a cat", model: FLASH, size: size).dig("generationConfig", "imageConfig", "aspectRatio")
          .should eq("16:9")
      end
    end

    it "refuses pixel dimensions of zero" do
      expect_raises(ArgumentError, /Gemini cannot generate an image of size "0x1024"/) do
        render(protocol, "a cat", model: FLASH, size: "0x1024")
      end
    end

    it "lists the sizes it takes when it refuses one" do
      expect_raises(ArgumentError, /such as 512, 512P, 512PX, 1K, 2K, 4K\.\z/) do
        render(protocol, "a cat", model: IMAGEN, size: "huge")
      end
    end

    # Addition: before a payload is rendered the URL names the protocol's
    # model, as `model_id(@model)` does upstream.
    it "names the protocol's model before a payload is rendered" do
      protocol(FLASH).images_url.should eq("models/gemini-2.5-flash-image:generateContent")
      protocol(IMAGEN).images_url.should eq("models/imagen-4.0-generate-001:predict")
    end
  end

  describe "#parse_image_response" do
    it "parses Imagen image API responses" do
      body = %({"predictions": [{"bytesBase64Encoded": "base64-image", "mimeType": "image/jpeg"}]})

      image = protocol.parse_image_response(response(body), model: IMAGEN).not_nil!

      image.data.should eq("base64-image")
      image.mime_type.should eq("image/jpeg")
      image.model.should eq(IMAGEN)
    end

    it "parses Gemini generateContent image responses" do
      body = %({
        "modelVersion": "gemini-2.5-flash-image-preview",
        "candidates": [{
          "content": {
            "parts": [
              {"text": "Here is an image."},
              {"inlineData": {"mimeType": "image/png", "data": "base64-image"}}
            ]
          }
        }],
        "usageMetadata": {
          "promptTokenCount": 10, "cachedContentTokenCount": 3, "candidatesTokenCount": 7, "thoughtsTokenCount": 2,
          "candidatesTokensDetails": [{"modality": "TEXT", "tokenCount": 2}, {"modality": "IMAGE", "tokenCount": 5}]
        }
      })

      image = protocol.parse_image_response(response(body), model: FLASH).not_nil!

      image.data.should eq("base64-image")
      image.mime_type.should eq("image/png")
      image.model.should eq("gemini-2.5-flash-image-preview")
      image.tokens.input.should eq(7)
      image.tokens.output.should eq(9)
      image.tokens.cache_read.should eq(3)

      image.model_info = model_from(%({"id": "gemini-2.5-flash-image", "name": "Nano Banana", "provider": "gemini",
        "pricing": {"text_tokens": {"standard": {"output_per_million": 7.5}},
                    "images": {"standard": {"output_per_million": 30.0}}}}))
      image.cost.output.not_nil!.should be_close(0.00018, 1e-10)
    end

    it "returns every Imagen sample the request generated" do
      body = %({"predictions": [{"bytesBase64Encoded": "first-image"}, {"bytesBase64Encoded": "second-image"}]})

      images = protocol.parse_image_responses(response(body), model: IMAGEN)

      images.map(&.data).should eq(%w[first-image second-image])
    end

    it "raises when Gemini generateContent returns no image" do
      answer = response(%({"candidates": [{"content": {"parts": [{"text": "No image here."}]}}]}))

      error = expect_raises(CrystalLLM::Error) { protocol.parse_image_response(answer, model: FLASH) }
      error.message.should eq("Gemini returned no image: No image here.")
      error.response.should be(answer)
      error.provider_message.should eq("No image here.")
    end

    it "treats blank text as a missing explanation" do
      error = missing_image(%({"candidates": [{"content": {"parts": [{"text": ""}, {"text": " "}]}}]}))

      error.message.to_s.should contain("Unexpected response format")
      error.provider_message.should be_nil
    end

    it "keeps text and thoughts out of redacted exceptions" do
      config = GeminiSpec.config
      config.redact_error_messages = true
      redacting = ImagesSpecProtocol.new(GeminiSpec.provider(config), GeminiSpec.model(FLASH))

      error = missing_image(%({"candidates": [{"finishReason": "STOP",
        "content": {"parts": [{"thought": true, "text": "internal"}, {"text": "private"}]}}]}), redacting)

      error.message.should eq("Gemini returned no image (STOP)")
      error.provider_message.should eq("private")
      error.error_code.should eq("STOP")
    end

    it "reports a blocked prompt even without candidates" do
      answer = response(%({"promptFeedback": {"blockReason": "SAFETY"}}))

      error = expect_raises(CrystalLLM::ContentFilterError) { protocol.parse_image_response(answer, model: FLASH) }
      error.response.should be(answer)
      error.error_code.should eq("SAFETY")
    end

    it "reports a safety block on a later candidate" do
      error = missing_image(%({"candidates": [{"finishReason": "STOP"}, {"finishReason": "SAFETY"}]}))

      error.should be_a(CrystalLLM::ContentFilterError)
      error.message.should eq("Gemini blocked image generation (SAFETY)")
      error.error_code.should eq("SAFETY")
    end

    it "reports the finish reason when the model runs out of tokens" do
      missing_image(%({"candidates": [{"finishReason": "MAX_TOKENS"}]}))
        .message.should eq("Gemini returned no image (MAX_TOKENS)")
    end

    it "keeps the response when feedback or candidates have the wrong shape" do
      [%({"promptFeedback": "bad"}), %({"candidates": [null]})].each do |body|
        answer = response(body)

        error = expect_raises(CrystalLLM::Error, /Unexpected response format/) do
          protocol.parse_image_response(answer, model: FLASH)
        end
        error.response.should be(answer)
        error.cause.should be_nil
      end
    end

    it "identifies a malformed response without treating it as a safety block" do
      error = missing_image("{}")

      error.class.should eq(CrystalLLM::Error)
      error.message.should eq("Unexpected response format from Gemini image generation API")
      error.response.should_not be_nil
    end

    # Carried over from the 1.16 specs: the Imagen defaults and failure.
    it "builds a Base64 image, PNG unless the response names another type" do
      image = protocol.parse_image_response(response(%({"predictions": [{"bytesBase64Encoded": "aGk="}]})),
        model: IMAGEN).not_nil!

      image.base64?.should be_true
      image.mime_type.should eq("image/png")
      String.new(image.to_blob).should eq("hi")
    end

    it "raises when no Imagen prediction carries image bytes" do
      expect_raises(CrystalLLM::Error, "Unexpected response format from Gemini image generation API") do
        protocol.parse_image_response(response(%({"predictions": [{}]})), model: IMAGEN)
      end
    end

    # Addition: every candidate's image, with the usage on the first only,
    # so summing across them gives the cost of the call.
    it "returns every Gemini candidate's image, the first carrying the usage" do
      body = %({
        "candidates": [
          {"content": {"parts": [{"inlineData": {"data": "b25l"}}]}},
          {"content": {"parts": [{"inlineData": {"mimeType": "image/webp", "data": "dHdv"}}]}}
        ],
        "usageMetadata": {"promptTokenCount": 5, "candidatesTokenCount": 20}
      })

      images = protocol.parse_image_responses(response(body), model: FLASH)

      images.map(&.data).should eq(%w[b25l dHdv])
      images.map(&.mime_type).should eq(%w[image/png image/webp])
      images.map(&.model).should eq([FLASH, FLASH])
      images[0].tokens.input.should eq(5)
      images[0].tokens.output.should eq(20)
      images[1].tokens.input.should be_nil
      images[1].tokens.output.should be_nil
    end
  end

  describe "#validate_paint_inputs!" do
    it "rejects masks for Gemini image models" do
      expect_raises(CrystalLLM::UnsupportedAttachmentError, /Unsupported attachment type: image mask/) do
        protocol(FLASH).validate_paint(with: png, mask: png.first)
      end
    end

    # Carried over from the 1.16 specs, and the reference a Gemini image
    # model takes.
    it "rejects references for Imagen and lets a plain generation through" do
      expect_raises(CrystalLLM::UnsupportedAttachmentError, /Unsupported attachment type: image reference/) do
        protocol(IMAGEN).validate_paint(with: png, mask: nil)
      end
      expect_raises(CrystalLLM::UnsupportedAttachmentError, /image reference/) do
        protocol(IMAGEN).validate_paint(with: nil, mask: png.first)
      end

      protocol(IMAGEN).validate_paint(with: nil, mask: nil).should be_nil
      protocol(FLASH).validate_paint(with: png, mask: nil).should be_nil
    end
  end

  describe "CrystalLLM::Providers::VertexAI::Gemini" do
    vertex_protocol = ->(id : String) do
      config = CrystalLLM::Configuration.new
      config.vertexai_project_id = "test"
      config.vertexai_location = "us"
      CrystalLLM::Providers::VertexAI::Gemini.new(CrystalLLM::Providers::VertexAI.new(config), GeminiSpec.model(id))
    end

    it "uses Vertex model paths for Gemini image models" do
      vertex_protocol.call("gemini-3-pro-image").images_url
        .should eq("projects/test/locations/us/publishers/google/models/gemini-3-pro-image:generateContent")
    end

    it "uses Vertex model paths for Imagen models" do
      vertex_protocol.call(IMAGEN).images_url
        .should eq("projects/test/locations/us/publishers/google/models/imagen-4.0-generate-001:predict")
    end
  end

  describe "#gemini_image_parts" do
    it "keeps every image in a candidate, between its text" do
      parts(IMAGE_PART, %({"text": "and"}), SECOND_PART).should eq(%w[one two])
    end

    it "leaves out the draft images a model thinks with" do
      thought = %({"inlineData": {"mimeType": "image/png", "data": "one"}, "thought": true})

      parts(thought, SECOND_PART).should eq(["two"])
    end

    it "leaves out inline data that is no image" do
      parts(%({"inlineData": {"mimeType": "audio/wav", "data": "x"}}), IMAGE_PART).should eq(["one"])
    end
  end

  # Additions: the operation through the provider and a local server.
  describe "#gemini_image_output_token_details" do
    it "counts response tokens without a text modality breakdown as text output" do
      details = protocol.output_token_details(json(%({"usageMetadata": {
        "candidatesTokenCount": 7, "thoughtsTokenCount": 2,
        "candidatesTokensDetails": [{"modality": "IMAGE", "tokenCount": 5}]
      }})))

      details.should eq({"text_tokens" => 4, "image_tokens" => 5})
    end
  end

  describe "#paint" do
    it "generates Imagen samples through predict" do
      answer = FakeLLM.json(%({"predictions": [
        {"bytesBase64Encoded": "b25l", "mimeType": "image/jpeg"}, {"bytesBase64Encoded": "dHdv"}
      ]}))

      GeminiSpec.with_server(answer) do |provider, requests|
        images = provider.paint("a cat", model: GeminiSpec.model(IMAGEN), size: "16:9", count: 2)

        requests.first.resource.should eq("/v1beta/models/imagen-4.0-generate-001:predict")
        requests.first.headers["x-goog-api-key"].should eq("test-key")
        json(requests.first.body).should eq(json(%({
          "instances": [{"prompt": "a cat"}], "parameters": {"sampleCount": 2, "aspectRatio": "16:9"}
        })))
        images.as(Array(CrystalLLM::Image)).map(&.mime_type).should eq(%w[image/jpeg image/png])
      end
    end

    it "edits an image with a Gemini image model through generateContent" do
      answer = FakeLLM.json(%({
        "candidates": [{"content": {"parts": [{"inlineData": {"mimeType": "image/png", "data": "aW1hZ2U="}}]}}],
        "usageMetadata": {"promptTokenCount": 12, "candidatesTokenCount": 1290},
        "modelVersion": "gemini-2.5-flash-image"
      }))
      ledger = Ledger.new
      CrystalLLM::Accounting::Usage.ledger = ledger

      GeminiSpec.with_server(answer) do |provider, requests|
        image = provider.paint("make it blue", model: GeminiSpec.model(FLASH), size: "1K", with: image_path)
          .as(CrystalLLM::Image)

        requests.first.resource.should eq("/v1beta/models/gemini-2.5-flash-image:generateContent")
        body = json(requests.first.body)
        body["contents"][0]["parts"][0].should eq(json(%({"text": "make it blue"})))
        body["contents"][0]["parts"][1]["inline_data"]["mime_type"].should eq("image/png")
        body["generationConfig"].should eq(json(%({"responseModalities": ["TEXT", "IMAGE"],
          "imageConfig": {"imageSize": "1K"}})))
        String.new(image.to_blob).should eq("image")
        image.tokens.input.should eq(12)
      end

      ledger.entries.map(&.operation).should eq(["image"])
      ledger.entries.first.tokens.output.should eq(1290)
    end

    it "refuses a mask for a Gemini image model before sending anything" do
      GeminiSpec.with_server(FakeLLM.json(%({}))) do |provider, requests|
        expect_raises(CrystalLLM::UnsupportedAttachmentError, /image mask/) do
          provider.paint("a cat", model: GeminiSpec.model(FLASH), size: nil, with: image_path, mask: image_path)
        end
        requests.should be_empty
      end
    end

    it "records the tokens a Gemini image model spent on an answer without an image" do
      answer = FakeLLM.json(%({
        "candidates": [{"finishReason": "IMAGE_SAFETY", "content": {"parts": [{"text": "I cannot draw that."}]}}],
        "usageMetadata": {"promptTokenCount": 9, "candidatesTokenCount": 6,
          "candidatesTokensDetails": [{"modality": "TEXT", "tokenCount": 6}]}
      }))
      ledger = Ledger.new
      CrystalLLM::Accounting::Usage.ledger = ledger

      model = model_from(%({"id": "#{FLASH}", "name": "Nano Banana", "provider": "gemini",
        "pricing": {"text_tokens": {"standard": {"input_per_million": 1.5, "output_per_million": 7.5}},
                    "images": {"standard": {"output_per_million": 30.0}}}}))
      GeminiSpec.with_server(answer) do |provider, _requests|
        error = expect_raises(CrystalLLM::ContentFilterError) { provider.paint("a cat", model: model, size: nil) }
        error.error_code.should eq("IMAGE_SAFETY")
      end

      ledger.entries.size.should eq(1)
      ledger.entries.first.status.should eq("failed")
      ledger.entries.first.cost.not_nil!.output.not_nil!.should be_close(0.000045, 1e-12)
      ledger.entries.first.tokens.input.should eq(9)
      ledger.entries.first.tokens.output.should eq(6)
    end
  end
end
