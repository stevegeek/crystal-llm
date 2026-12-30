# ported from spec/ruby_llm/protocols/cohere/ocr_spec.rb @ ruby_llm 2.3.0.

require "../cohere_helper"

private MODEL = "parse-v5.0"

private def protocol
  CohereSpec.protocol(nil)
end

private def parse(body : String) : CrystalLLM::OCR
  protocol.parse_ocr_response(CohereSpec.response(JSON.parse(body)), model: MODEL)
end

describe CrystalLLM::Protocols::Cohere::OCR do
  it "posts to the v2 parse endpoint" do
    protocol.ocr_url.should eq("v2/parse")
  end

  it "sends remote images without downloading them" do
    payload = protocol.render_ocr_payload(CrystalLLM::Attachment.new("https://example.com/invoice.png"),
      model: MODEL)

    payload.should eq(JSON.parse(%({"model": "parse-v5.0", "output_format": "markdown",
      "document": {"type": "image_url", "image_url": "https://example.com/invoice.png"}})).as_h)
  end

  it "inlines local images and accepts blocks output with the single image page" do
    payload = protocol.render_ocr_payload(CohereSpec.image, model: MODEL, pages: [0],
      provider_options: JSON.parse(%({"output_format": "blocks"})).as_h).as(CrystalLLM::Protocol::Payload)

    payload["document"].should eq(JSON.parse({type: "image_url", image_url: CohereSpec.image.for_llm}.to_json))
    payload["output_format"].should eq("blocks")
    payload.has_key?("pages").should be_false
  end

  it "rejects PDFs that the public Parse API cannot accept" do
    expect_raises(CrystalLLM::UnsupportedAttachmentError, /application\/pdf/) do
      protocol.render_ocr_payload(CrystalLLM::Attachment.new("https://example.com/invoice.pdf"), model: MODEL)
    end
  end

  it "rejects page selections beyond the single image" do
    expect_raises(ArgumentError, /one image/) do
      protocol.render_ocr_payload(CohereSpec.image, model: MODEL, pages: [1])
    end
  end

  it "normalizes Markdown while preserving image details, billed pages, and raw data" do
    image = %({"id": "img-0", "description": "Ruby logo", "bounding_box": {"top_left_x": 12}})
    page = %({"type": "markdown", "index": 0, "markdown": {"content": "# Ruby", "images": [#{image}]}})
    body = %({"pages": [#{page}], "meta": {"billed_units": {"pages": 1}}})

    result = parse(body)

    result.pages.first.markdown.should eq("# Ruby")
    result.pages.first.images.should eq(JSON.parse("[#{image}]"))
    result.pages.first.raw.should eq(JSON.parse(page))
    result.raw.should eq(JSON.parse(body))
    result.usage.should eq(JSON.parse(%({"pages": 1})))
    result.model.should eq(MODEL)
  end

  it "preserves block order and exposes image and table metadata" do
    image = %({"id": "img-0", "description": "Ruby logo"})
    table = %({"html": "<table><tr><td>Ruby</td></tr></table>", "bounding_box": {"top_left_x": 3}})
    page = %({"type": "blocks", "index": 0, "blocks": [
      {"type": "text", "text": {"content": "# Languages"}},
      {"type": "table", "table": #{table}},
      {"type": "image", "image": #{image}},
      {"type": "other"}]})

    result = parse(%({"pages": [#{page}]}))

    result.markdown.should eq("# Languages\n\n<table><tr><td>Ruby</td></tr></table>\n\n![Ruby logo](img-0)")
    result.pages.first.images.should eq(JSON.parse("[#{image}]"))
    result.pages.first.tables.should eq(JSON.parse("[#{table}]"))
    result.pages.first.raw.should eq(JSON.parse(page))
  end

  it "requires the pages of a response, and the blocks of a page without Markdown" do
    expect_raises(KeyError, /pages/) { parse("{}") }
    expect_raises(KeyError, /blocks/) { parse(%({"pages": [{"index": 0}]})) }
  end

  it "reads a document through the provider" do
    body = %({"pages": [{"index": 0, "markdown": {"content": "# Ruby"}}], "meta": {"billed_units": {"pages": 1}}})
    CohereSpec.with_server(FakeLLM.json(body)) do |provider, requests|
      result = provider.ocr(CohereSpec.image_path, model: CohereSpec.model(MODEL))

      requests.first.resource.should eq("/v2/parse")
      JSON.parse(requests.first.body)["document"]["type"].should eq("image_url")
      result.markdown.should eq("# Ruby")
    end
  end
end
