# ported from the live examples of spec/ruby_llm/ocr_spec.rb @ ruby_llm 2.3.0,
# replayed from their cassettes against a local server.
require "./spec_helper"
require "./support/live_cassette"
require "./support/vertexai_provider"

private PDF = File.join(__DIR__, "fixtures", "sample.pdf")
private CSV = File.join(__DIR__, "fixtures", "sample.csv")

private def cassette(name : String) : String
  "ocr_basic_functionality_#{name}"
end

describe CrystalLLM::OCR do
  it "mistral/mistral-ocr-latest extracts markdown from a PDF" do
    LiveCassette.with(cassette("mistral_mistral-ocr-latest_extracts_markdown_from_a_pdf"), "mistral") do |context|
      ocr = context.ocr(PDF, model: "mistral-ocr-latest", provider: :mistral)

      ocr.pages.should_not be_empty
      ocr.pages.first.index.should eq(0)
      ocr.markdown.should match(/sample pdf/i)
      ocr.model.should eq("mistral-ocr-latest")
    end
  end

  it "moonshot/kimi-k3 extracts markdown from a PDF" do
    LiveCassette.with(cassette("moonshot_kimi-k3_extracts_markdown_from_a_pdf"), "moonshot") do |context, requests|
      ocr = context.ocr(PDF, model: "kimi-k3", provider: :moonshot)

      ocr.pages.size.should eq(1)
      ocr.markdown.should match(/sample pdf/i)
      ocr.model.should eq("kimi-k3")
      requests.map(&.method).should eq(%w[POST GET DELETE])
    end
  end

  it "mistral/mistral-ocr-latest extracts markdown from a CSV file" do
    LiveCassette.with(cassette("mistral_mistral-ocr-latest_extracts_markdown_from_a_csv_file"), "mistral") do |context|
      ocr = context.ocr(CSV, model: "mistral-ocr-latest", provider: :mistral)

      ocr.pages.size.should eq(1)
      ocr.markdown.should contain("12345")
    end
  end

  it "vertexai/mistral-ocr-2505 extracts markdown from a PDF" do
    StubServer.run do |stubs|
      CrystalLLM::Provider.register(:vertexai, CrystalLLM::Providers::VertexAI)
      LiveCassette.stubs(cassette("vertexai_mistral-ocr-2505_extracts_markdown_from_a_pdf"), stubs,
        {"<GOOGLE_CLOUD_PROJECT>" => "test-project"})
      context = CrystalLLM::Context.new(VertexSpec.config(stubs.base))

      ocr = context.ocr(PDF, model: "mistral-ocr-2505", provider: :vertexai)

      ocr.pages.size.should eq(1)
      ocr.markdown.should match(/sample pdf/i)
      ocr.model.should eq("mistral-ocr-2505")
      ocr.usage.not_nil!["pages_processed"].should eq(1)
    end
  end

  it "azure/mistral-document-ai-2512 extracts markdown from a PDF" do
    LiveCassette.with(cassette("azure_mistral-document-ai-2512_extracts_markdown_from_a_pdf"), "azure") do |context|
      ocr = context.ocr(PDF, model: "mistral-document-ai-2512", provider: :azure)

      ocr.pages.size.should eq(1)
      ocr.markdown.should match(/sample pdf/i)
      ocr.model.should eq("mistral-document-ai-2512")
      ocr.usage.not_nil!["pages_processed"].should eq(1)
    end
  end

  it "mistral/mistral-ocr-latest passes options through in provider vocabulary" do
    name = cassette("mistral_mistral-ocr-latest_passes_options_through_in_provider_vocabulary")
    LiveCassette.with(name, "mistral") do |context, requests|
      ocr = context.ocr(PDF, model: "mistral-ocr-latest", provider: :mistral, pages: [0])

      JSON.parse(requests.first.body)["pages"].should eq([0])
      ocr.pages.size.should eq(1)
      ocr.usage.not_nil!["pages_processed"].should eq(1)
    end
  end
end
