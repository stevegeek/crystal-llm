# ported from spec/ruby_llm/providers/mistral/ocr_spec.rb @ ruby_llm 2.3.0.

require "../../spec_helper"
require "../../support/mistral_provider"

private FIXTURES = Path[__DIR__].parent.parent / "fixtures"

private def render(file, **options) : MistralSpec::Payload
  attachment = file.is_a?(CrystalLLM::Attachment) ? file : CrystalLLM::Attachment.new(file)
  MistralSpec.chat_completions.render_ocr_payload(attachment, **options, model: "mistral-ocr-latest")
    .as(MistralSpec::Payload)
end

describe CrystalLLM::Providers::Mistral::OCR do
  describe "#render_ocr_payload" do
    it "sends remote documents as document_url references" do
      render("https://example.com/report.pdf").should eq(CrystalLLM::Support::JSONValue.object(
        model: "mistral-ocr-latest",
        document: {type: "document_url", document_url: "https://example.com/report.pdf"}
      ))
    end

    it "inlines local documents as base64 data URIs" do
      payload = render(CrystalLLM::Attachment.new(IO::Memory.new("%PDF-1.4 sample"), filename: "sample.pdf"))

      payload["document"]["type"].should eq("document_url")
      payload["document"]["document_url"].as_s.should start_with("data:application/pdf;base64,")
    end

    it "sends images through the image_url variant" do
      payload = render(FIXTURES / "ruby.png")

      payload["document"]["type"].should eq("image_url")
      payload["document"]["image_url"].as_s.should start_with("data:image/png;base64,")
    end

    it "inlines text files as base64 data URIs" do
      payload = render(FIXTURES / "ruby.txt")

      payload["document"]["type"].should eq("document_url")
      payload["document"]["document_url"].as_s.should start_with("data:text/plain;base64,")
    end

    it "inlines XML documents as base64 data URIs" do
      payload = render(FIXTURES / "ruby.xml")

      payload["document"]["type"].should eq("document_url")
      payload["document"]["document_url"].as_s.should start_with("data:application/xml;base64,")
    end

    it "merges options into the payload in Mistral vocabulary" do
      payload = render("https://example.com/report.pdf", pages: [0],
        provider_options: CrystalLLM::Support::JSONValue.object(include_image_base64: true, table_format: "html"))

      payload["pages"].should eq(JSON.parse("[0]"))
      payload["include_image_base64"].should eq(true)
      payload["table_format"].should eq("html")
    end
  end

  describe "#parse_ocr_response" do
    it "builds an OCR result from pages, model, and usage_info" do
      body = JSON.parse(<<-JSON)
        {
          "pages": [
            {"index": 0, "markdown": "# Hello", "images": [], "tables": []},
            {"index": 1, "markdown": "World", "images": [], "tables": []}
          ],
          "model": "mistral-ocr-latest",
          "usage_info": {"pages_processed": 2, "doc_size_bytes": 123}
        }
        JSON

      ocr = MistralSpec.chat_completions.parse_ocr_response(MistralSpec.response(body), model: "mistral-ocr-2505")

      ocr.pages.map(&.index).should eq([0, 1])
      ocr.pages.first.markdown.should eq("# Hello")
      ocr.markdown.should eq("# Hello\n\nWorld")
      ocr.model.should eq("mistral-ocr-latest")
      ocr.usage.should eq(JSON.parse(%({"pages_processed": 2, "doc_size_bytes": 123})))
      ocr.raw.should eq(body)
    end

    it "falls back to the requested model" do
      ocr = MistralSpec.chat_completions.parse_ocr_response(MistralSpec.response({"pages" => [] of String}),
        model: "mistral-ocr-latest")

      ocr.model.should eq("mistral-ocr-latest")
      ocr.pages.should be_empty
    end
  end

  describe "#ocr" do
    it "posts the document to the OCR endpoint" do
      reply = FakeLLM.json({pages: [{index: 0, markdown: "# Hello"}], model: "mistral-ocr-latest"})
      MistralSpec.with_server(reply) do |provider, requests|
        ocr = provider.ocr("https://example.com/report.pdf", model: MistralSpec.model("mistral-ocr-latest"))

        ocr.markdown.should eq("# Hello")
        requests.first.resource.should eq("/v1/ocr")
        JSON.parse(requests.first.body)["document"]["document_url"].should eq("https://example.com/report.pdf")
      end
    end
  end
end
