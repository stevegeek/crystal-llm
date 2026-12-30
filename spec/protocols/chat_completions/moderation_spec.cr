# ported from spec/ruby_llm/protocols/chat_completions/moderation_spec.rb @ ruby_llm 2.3.0.

require "../../spec_helper"
require "../../support/openai_provider"

private def protocol : CrystalLLM::Protocols::ChatCompletions
  OpenAISpec.chat_completions
end

private def images(*urls : String) : Array(CrystalLLM::Attachment)
  CrystalLLM::Attachment.wrap(urls.to_a)
end

describe CrystalLLM::Protocols::ChatCompletions::Moderation do
  it "preserves the raw response alongside normalized verdicts" do
    body = JSON.parse(%({"id": "moderation-request", "results": [{"flagged": false, "categories": {},
      "category_scores": {"violence": 0.02}}]}))

    result = protocol.parse_moderation_response(OpenAISpec.response(body), model: "omni-moderation-latest")

    result.raw.should eq(body)
    result.id.should eq("moderation-request")
    result.model.should eq("omni-moderation-latest")
    result.flagged?.should be_false
    result.category_scores.should eq({"violence" => 0.02})
  end

  it "raises the error a successful status carried" do
    response = OpenAISpec.response({error: {message: "Invalid image", code: "invalid_image"}})

    error = expect_raises(CrystalLLM::Error, /Invalid image/) do
      protocol.parse_moderation_response(response, model: "omni-moderation-latest")
    end
    error.error_code.should eq("invalid_image")
    error.response.should be(response)
  end

  describe "#render_moderation_payload" do
    it "renders text moderation payloads unchanged" do
      payload = protocol.render_moderation_payload("check this", model: "omni-moderation-latest",
        provider_options: JSON.parse(%({"metadata": {"source": "spec"}})).as_h)

      payload.should eq(JSON.parse(
        %({"model": "omni-moderation-latest", "input": "check this", "metadata": {"source": "spec"}})).as_h)
    end

    it "renders text and image moderation payloads as content parts" do
      payload = protocol.render_moderation_payload("check this", model: "omni-moderation-latest",
        with: images("https://example.com/safe.png", "https://example.com/also-safe.png"))

      payload.should eq(JSON.parse(%({"model": "omni-moderation-latest", "input": [
        {"type": "text", "text": "check this"},
        {"type": "image_url", "image_url": {"url": "https://example.com/safe.png"}},
        {"type": "image_url", "image_url": {"url": "https://example.com/also-safe.png"}}]})).as_h)
    end

    it "renders image-only moderation payloads" do
      payload = protocol.render_moderation_payload(nil, model: "omni-moderation-latest",
        with: images("https://example.com/safe.png"))

      payload["input"].should eq(JSON.parse(
        %([{"type": "image_url", "image_url": {"url": "https://example.com/safe.png"}}])))
    end

    it "rejects non-image attachments" do
      attachment = CrystalLLM::Attachment.new(IO::Memory.new("hello"), filename: "note.txt")

      expect_raises(CrystalLLM::UnsupportedAttachmentError, /text\/plain/) do
        protocol.render_moderation_payload(nil, model: "omni-moderation-latest", with: [attachment])
      end
    end
  end

  describe "#moderate" do
    it "posts to moderations and returns the verdict" do
      reply = FakeLLM.json({id: "modr-1", results: [{flagged: true, categories: {violence: true},
                                                     category_scores: {violence: 0.9}}]})

      OpenAISpec.with_server(reply) do |provider, requests|
        moderation = provider.moderate("check this", model: OpenAISpec.model("omni-moderation-latest"))

        moderation.flagged?.should be_true
        requests.first.resource.should eq("/v1/moderations")
        JSON.parse(requests.first.body).should eq(JSON.parse(
          %({"model": "omni-moderation-latest", "input": "check this"})))
      end
    end
  end
end
