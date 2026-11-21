# ported from spec/ruby_llm/ocr_spec.rb @ ruby_llm 2.2.3

require "./spec_helper"
require "./support/fake_operations"

describe CrystalLLM::OCR do
  describe "#pages" do
    it "preserves a normalized page and its unmodified provider data" do
      raw = JSON.parse(%({"index": 0, "markdown": {"content": "# Ruby"}}))
      page = CrystalLLM::OCR::Page.new(index: 0, markdown: "# Ruby", raw: raw)
      result = CrystalLLM::OCR.new(pages: [page], model: "ocr-1")

      result.pages.first.should eq(page)
      result.pages.first.raw.should eq(raw)
      result.markdown.should eq("# Ruby")
    end

    it "continues converting hash pages with their original metadata" do
      raw = JSON.parse(%({"markdown": "# Ruby", "images": [], "tables": []}))
      result = CrystalLLM::OCR.new(pages: [raw], model: "ocr-1")
      page = result.pages.first

      {page.index, page.markdown, page.images, page.tables}
        .should eq({0, "# Ruby", JSON.parse("[]"), JSON.parse("[]")})
      page.raw.should eq(raw)
    end

    it "numbers pages by their position unless the provider numbers them" do
      result = CrystalLLM::OCR.new(pages: JSON.parse(%([{"markdown": "one"}, {"index": 7, "markdown": "two"},
        {"index": 9}])), model: "ocr-1")

      result.pages.map(&.index).should eq([0, 7, 9])
      result.markdown.should eq("one\n\ntwo")
      result.inspect.should eq(%(#<CrystalLLM::OCR model: "ocr-1", pages: 3>))
    end

    it "has no page for a provider that returned none" do
      CrystalLLM::OCR.new(pages: nil, model: "ocr-1").pages.should be_empty
      CrystalLLM::OCR.new(pages: JSON::Any.new(nil), model: "ocr-1").markdown.should eq("")
      CrystalLLM::OCR.new(pages: {markdown: "only"}, model: "ocr-1").pages.map(&.markdown).should eq(["only"])
      CrystalLLM::OCR.new(pages: CrystalLLM::OCR::Page.new(markdown: "one"), model: "ocr-1").pages.size.should eq(1)
    end
  end

  describe ".ocr" do
    it "extracts markdown from a document" do
      reply = FakeLLM.json({model: "ocr-1", pages: [{index: 0, markdown: "# Sample PDF"}, {index: 1, markdown: "More"}],
                            usage: {pages_processed: 2}})
      FakeOps.with_server(reply) do |requests|
        ocr = CrystalLLM.ocr(IO::Memory.new("%PDF-1.4"), model: "ocr-1", provider: :fakeops)

        ocr.pages.size.should eq(2)
        ocr.pages.first.index.should eq(0)
        ocr.markdown.should eq("# Sample PDF\n\nMore")
        ocr.model.should eq("ocr-1")
        ocr.usage.try(&.["pages_processed"]).should eq(2)
        ocr.raw.try(&.["model"]).should eq("ocr-1")
        ocr.crystal_llm_usage_entries.map(&.operation).should eq(["ocr"])
        {requests.first.method, requests.first.resource}.should eq({"POST", "/v1/ocr"})
      end
    end

    it "uses the default OCR model when none is given" do
      FakeOps.with_server(FakeLLM.json({pages: [{markdown: "Text"}]})) do |requests|
        CrystalLLM.config.default_ocr_model = "default-reader"

        CrystalLLM::OCR.ocr(IO::Memory.new("%PDF-1.4"), provider: :fakeops).model.should eq("default-reader")
        FakeOps.body(requests.first)["model"].should eq("default-reader")
      end
    end

    it "passes pages and options through in provider vocabulary" do
      FakeOps.with_server(FakeLLM.json({pages: [{markdown: "Text"}]})) do |requests|
        CrystalLLM.ocr(IO::Memory.new("%PDF-1.4"), model: "ocr-1", provider: :fakeops, pages: [0, 1],
          provider_options: {table_format: "html"})

        body = FakeOps.body(requests.first)
        {body["pages"], body["table_format"]}.should eq({JSON.parse("[0, 1]"), "html"})
      end
    end

    it "raises a clear error on providers without OCR support" do
      FakeLLM.register
      CrystalLLM.config.fake_api_key = "fake-key"

      expect_raises(CrystalLLM::Error, /doesn't support OCR/) do
        CrystalLLM.ocr(IO::Memory.new("%PDF-1.4"), model: "fake-1", provider: :fake, assume_model_exists: true)
      end
    end

    it "validates model existence" do
      expect_raises(CrystalLLM::ModelNotFoundError) do
        CrystalLLM.ocr(IO::Memory.new("%PDF-1.4"), model: "invalid-ocr-model")
      end
    end
  end
end
