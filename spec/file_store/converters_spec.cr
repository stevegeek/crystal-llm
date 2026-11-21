require "../spec_helper"
require "../support/file_store_contract"
require "../support/fake_operations"

# ported from spec/ruby_llm/file_store/converters_spec.rb @ ruby_llm 2.2.3
# Converters are `Converters::Base` objects or Procs taking an Attachment.
# Where ruby_llm stubs a constant, the spec lowers `Office.max_size`; where
# it stubs `RubyLLM.ocr`, the OCR converter calls a scripted OCR provider
# (FakeOps) and the spec reads the request. "builds an OCR converter with the
# options it is given" is the same check as the first OCR example and is
# folded into it.

private def fixture(name : String) : CrystalLLM::Attachment
  CrystalLLM::Attachment.new(FileStoreSpec.fixture_path(name))
end

private def text_file(content : String, filename : String) : CrystalLLM::Attachment
  CrystalLLM::Attachment.new(IO::Memory.new(content), filename: filename)
end

private def convert(attachment : CrystalLLM::Attachment, config : CrystalLLM::Configuration,
                    local : Bool = false) : String?
  CrystalLLM::FileStore::Converters.convert(attachment, config: config, local: local)
end

private def with_max_size(size : Int32, &)
  CrystalLLM::FileStore::Converters::Office.max_size = size
  yield
ensure
  CrystalLLM::FileStore::Converters::Office.max_size = CrystalLLM::FileStore::Converters::Office::MAX_SIZE
end

# A local converter that reads nothing.
private class NothingHere < CrystalLLM::FileStore::Converters::Base
  def call(attachment : CrystalLLM::Attachment) : String?
    nil
  end

  def local? : Bool
    true
  end
end

describe CrystalLLM::FileStore::Converters do
  it "reads text files as they are" do
    config = CrystalLLM::Configuration.new

    convert(fixture("sample.csv"), config).not_nil!.should start_with("invoice,amount,due\n12345")
    convert(fixture("ruby.xml"), config).not_nil!.should contain("<truism>Ruby is the best</truism>")
  end

  it "reads nothing from a file no converter knows" do
    config = CrystalLLM::Configuration.new

    convert(fixture("ruby.png"), config).should be_nil
    convert(fixture("sample.pdf"), config).should be_nil
  end

  it "reads Word, Excel, and PowerPoint files on this machine" do
    config = CrystalLLM::Configuration.new

    convert(fixture("sample.docx"), config).should eq(
      "RubyLLM document attachment probe. The project codename is BLUE-LANTERN-42. The approval status is ready."
    )
    convert(fixture("sample.xlsx"), config)
      .should eq("## rubyllm_spreadsheet_probe\nlabel\tvalue\nspreadsheet_code\tORCHID-97\nstatus\tready")
    convert(fixture("sample.pptx"), config)
      .should eq("## Slide 1\n\nQuarterly review\nRevenue & costs\n\n## Slide 2\n\nThe launch code is SILVER-FERN-8")
  end

  it "keeps the order of slides in the deck" do
    convert(fixture("sample.pptx"), CrystalLLM::Configuration.new).not_nil!.should start_with("## Slide 1\n\nQuarterly review")
  end

  it "reads an Office file that uses other prefixes and relative part paths" do
    convert(fixture("sample-prefixed.xlsx"), CrystalLLM::Configuration.new)
      .should eq("## Second\ninline\n\n## First\nORCHID-97\t7")
  end

  it "gives up on a workbook whose text passes the limit, as padding can without inflating much" do
    config = CrystalLLM::Configuration.new
    convert(fixture("sample-wide.xlsx"), config).not_nil!.size.should be > 16_000

    with_max_size(2_000) { convert(fixture("sample-wide.xlsx"), config).should be_nil }
  end

  it "reads the entities XML defines and no others" do
    CrystalLLM::FileStore::Converters::Office::Markup.unescape("&amp;lt; &#233; &#xe9; &nbsp;").should eq("&lt; é é &nbsp;")
  end

  it "stops local extraction at the first converter that is not local" do
    config = CrystalLLM::Configuration.new
    paid = ->(_file : CrystalLLM::Attachment) { raise "a paid converter must wait" }
    config.file_converters = {"application/pdf" => [NothingHere.new, paid]}

    convert(fixture("sample.pdf"), config, local: true).should be_nil
  end

  it "reads nothing from a truncated Office file" do
    config = CrystalLLM::Configuration.new
    content = FileStoreSpec.fixture("sample.docx").to_slice

    convert(text_file(String.new(content[0, 200]), "cut.docx"), config).should be_nil
    convert(text_file(String.new(content[content.size - 30, 30]), "tail.docx"), config).should be_nil
  end

  it "reads nothing from a broken Office file" do
    convert(text_file("not a zip", "notes.docx"), CrystalLLM::Configuration.new).should be_nil
  end

  it "refuses an Office file whose part inflates past its limit" do
    with_max_size(100) { convert(fixture("sample.docx"), CrystalLLM::Configuration.new).should be_nil }
  end

  it "refuses an Office file whose part inflates past the size it declares" do
    bytes = FileStoreSpec.fixture("sample.docx").to_slice.dup
    name = "word/document.xml".to_slice
    position = (0..bytes.size - name.size).to_a.reverse.find { |index| bytes[index, name.size] == name }.not_nil!
    IO::ByteFormat::LittleEndian.encode(10_u32, bytes[position - 22, 4])

    convert(text_file(String.new(bytes), "lying.docx"), CrystalLLM::Configuration.new).should be_nil
  end

  it "says which converters run on this machine for free" do
    CrystalLLM::FileStore::Converters::Text.local?.should be_true
    CrystalLLM::FileStore::Converters::Office.local?.should be_true
    CrystalLLM::FileStore::Converters::Text.new.local?.should be_true
    CrystalLLM::FileStore::Converters::Office.new.local?.should be_true
    CrystalLLM::FileStore::Converters::OCR.new.local?.should be_false
  end

  it "tries configured converters first, exact types before wildcards, then the built-in ones" do
    config = CrystalLLM::Configuration.new
    calls = [] of String
    config.file_converters = {
      "image/*"   => ->(_file : CrystalLLM::Attachment) { calls << "wildcard"; "wildcard" },
      "image/png" => [->(_file : CrystalLLM::Attachment) { calls << "empty"; "  " },
                      ->(_file : CrystalLLM::Attachment) { calls << "exact"; nil }],
      "text/csv" => ->(_file : CrystalLLM::Attachment) { nil },
    }

    convert(fixture("ruby.png"), config).should eq("wildcard")
    calls.should eq(%w[empty exact wildcard])
    convert(fixture("sample.csv"), config).not_nil!.should start_with("invoice")
  end

  it "scrubs text a converter returns in a broken encoding" do
    config = CrystalLLM::Configuration.new
    config.file_converters["text/plain"] = ->(_file : CrystalLLM::Attachment) { String.new(Bytes[0xFF]) + " text" }

    convert(text_file("a", "a.txt"), config).should eq("� text")
  end

  it "moves on from a converter that returns only blanks" do
    config = CrystalLLM::Configuration.new
    config.file_converters["text/plain"] = [->(_file : CrystalLLM::Attachment) { " \n" },
                                            ->(_file : CrystalLLM::Attachment) { "found" }]

    convert(text_file("a", "a.txt"), config).should eq("found")
  end

  it "takes */* for every type" do
    config = CrystalLLM::Configuration.new
    config.file_converters = {"*/*" => ->(file : CrystalLLM::Attachment) { "read #{file.filename}" }}

    convert(fixture("sample.csv"), config).should eq("read sample.csv")
  end

  describe CrystalLLM::FileStore::Converters::OCR do
    it "reads a file with CrystalLLM.ocr and the options it was given" do
      reply = FakeLLM.json({model: "m", pages: [{markdown: "# Scanned"}, {markdown: "Page two"}]})
      FakeOps.with_server(reply) do |requests|
        attachment = fixture("ruby.png")

        CrystalLLM::FileStore::Converters::OCR.new(model: "mistral-ocr-latest", provider: :fakeops)
          .call(attachment).should eq("# Scanned\n\nPage two")
        body = FakeOps.body(requests.first)
        {requests.first.resource, body["model"], body["document"]}.should eq({"/v1/ocr", "mistral-ocr-latest", "ruby.png"})
      end
    end
  end

  it "returns the text converter, which reads a file as it is" do
    text = CrystalLLM::Attachment.new(IO::Memory.new(%({"a":1})), filename: "rows.ndjson")

    CrystalLLM::FileStore::Converters::Text.call(text).should eq(%({"a":1}))
  end

  it "reads a type registered with a built-in converter" do
    config = CrystalLLM::Configuration.new
    store = CrystalLLM::FileStore::Memory.new
    store.write("talk.srt", "1\n00:00:01,000 --> 00:00:02,000\nHello\n")

    store.text("talk.srt", config: config).should be_nil
    config.file_converters["application/x-subrip"] = CrystalLLM::FileStore::Converters::Text
    store.text("talk.srt", config: config).not_nil!.should contain("Hello")
  end

  it "keeps a context's converters apart from the global ones" do
    context = CrystalLLM.context do |config|
      config.file_converters["image/*"] = CrystalLLM::FileStore::Converters::OCR.new
    end

    context.config.file_converters.has_key?("image/*").should be_true
    CrystalLLM.config.file_converters.has_key?("image/*").should be_false
  end

  it "runs a block converter, local when it says so" do
    local = CrystalLLM::FileStore::Converters::Block.new(local: true) { |file| "read #{file.filename}" }
    config = CrystalLLM::Configuration.new
    config.file_converters["text/plain"] = local

    local.local?.should be_true
    convert(text_file("a", "a.txt"), config, local: true).should eq("read a.txt")
  end
end
