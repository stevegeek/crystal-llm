require "../../spec_helper"
require "compress/deflate"
require "digest/crc32"

# ported from spec/ruby_llm/file_store/converters/office_spec.rb @ ruby_llm 2.2.3
# Where ruby_llm stubs MAX_SIZE, the spec lowers `Office.max_size`.
# Not ported: "never raises out of FileStore#text, whatever goes wrong
# inside it", which stubs `Zip.new` to raise. "reads unclosed tags in linear
# time" runs without Ruby's `Regexp.timeout`, which has no counterpart: the
# scanner uses no regular expression across tags.
module OfficeSpec
  extend self

  alias Office = CrystalLLM::FileStore::Converters::Office

  # Writes a zip by hand. With *zip64*, every central entry says its sizes
  # are in a Zip64 extra field, the way streaming zip writers do; *declared*
  # overrides the uncompressed size that field gives.
  def zip_of(parts : Hash(String, String), zip64 : Bool = false, zip64_directory : Bool = false,
             declared : Int64? = nil) : Bytes
    body = IO::Memory.new
    central = IO::Memory.new
    parts.each do |name, xml|
      data = deflate(xml.to_slice)
      crc = Digest::CRC32.checksum(xml.to_slice)
      central_entry(central, name, xml.to_slice, data, body.size.to_i64, crc, zip64 ? (declared || xml.bytesize.to_i64) : nil)
      body << "PK\x03\x04"
      {20, 0, 8, 0, 0}.each { |value| u16(body, value) }
      u32(body, crc)
      u32(body, data.size)
      u32(body, xml.bytesize)
      u16(body, name.bytesize)
      u16(body, 0)
      body << name
      body.write(data)
    end
    finish(body, central, parts.size, zip64_directory)
  end

  def deflate(bytes : Bytes) : Bytes
    io = IO::Memory.new
    Compress::Deflate::Writer.open(io) { |writer| writer.write(bytes) }
    io.to_slice
  end

  private def central_entry(io : IO, name : String, xml : Bytes, data : Bytes, offset : Int64, crc : UInt32,
                            zip64_size : Int64?) : Nil
    extra = IO::Memory.new
    if zip64_size
      u16(extra, 1)
      u16(extra, 16)
      u64(extra, zip64_size)
      u64(extra, data.size)
    end
    compressed, size = zip64_size ? {0xFFFFFFFF_u32, 0xFFFFFFFF_u32} : {data.size.to_u32, xml.size.to_u32}
    io << "PK\x01\x02"
    {45, 45, 0, 8, 0, 0}.each { |value| u16(io, value) }
    u32(io, crc)
    u32(io, compressed)
    u32(io, size)
    u16(io, name.bytesize)
    u16(io, extra.size)
    {0, 0, 0}.each { |value| u16(io, value) }
    u32(io, 0)
    u32(io, offset)
    io << name
    io.write(extra.to_slice)
  end

  private def finish(body : IO::Memory, central : IO::Memory, count : Int32, zip64_directory : Bool) : Bytes
    start = body.size
    output = IO::Memory.new
    output.write(body.to_slice)
    output.write(central.to_slice)
    if zip64_directory
      record = output.size
      output << "PK\x06\x06"
      u64(output, 44)
      u16(output, 45)
      u16(output, 45)
      u32(output, 0)
      u32(output, 0)
      u64(output, count)
      u64(output, count)
      u64(output, central.size)
      u64(output, start)
      output << "PK\x06\x07"
      u32(output, 0)
      u64(output, record)
      u32(output, 1)
      output << "PK\x05\x06"
      {0, 0, 0xFFFF, 0xFFFF}.each { |value| u16(output, value) }
      u32(output, 0xFFFFFFFF)
      u32(output, 0xFFFFFFFF)
      u16(output, 0)
      return output.to_slice
    end
    output << "PK\x05\x06"
    {0, 0, count, count}.each { |value| u16(output, value) }
    u32(output, central.size)
    u32(output, start)
    u16(output, 0)
    output.to_slice
  end

  private def u16(io : IO, value : Int) : Nil
    io.write_bytes(value.to_u16, IO::ByteFormat::LittleEndian)
  end

  private def u32(io : IO, value : Int) : Nil
    io.write_bytes(value.to_u32, IO::ByteFormat::LittleEndian)
  end

  private def u64(io : IO, value : Int) : Nil
    io.write_bytes(value.to_u64, IO::ByteFormat::LittleEndian)
  end

  def text_of(bytes : Bytes, filename : String) : String?
    CrystalLLM::FileStore::Converters.convert(
      CrystalLLM::Attachment.new(IO::Memory.new(bytes), filename: filename), config: CrystalLLM::Configuration.new)
  end

  def docx(body : String, zip64 : Bool = false, zip64_directory : Bool = false, declared : Int64? = nil) : String?
    parts = {"word/document.xml" => "<w:document><w:body>#{body}</w:body></w:document>"}
    text_of(zip_of(parts, zip64: zip64, zip64_directory: zip64_directory, declared: declared), "a.docx")
  end

  def with_max_size(size : Int32, &)
    Office.max_size = size
    yield
  ensure
    Office.max_size = Office::MAX_SIZE
  end

  # Finds the last occurrence of *text* in *bytes*.
  def rindex(bytes : Bytes, text : String) : Int32
    needle = text.to_slice
    (0..bytes.size - needle.size).to_a.reverse.find { |index| bytes[index, needle.size] == needle }.not_nil!
  end

  STYLES = <<-XML
    <styleSheet>
      <numFmts count="3">
        <numFmt numFmtId="164" formatCode="yyyy\\-mm\\-dd"/>
        <numFmt numFmtId="165" formatCode="0.00&quot; days&quot;"/>
        <numFmt numFmtId="166" formatCode="[h]:mm:ss"/>
      </numFmts>
      <cellStyleXfs count="1"><xf numFmtId="14"/></cellStyleXfs>
      <cellXfs count="7">
        <xf numFmtId="0"/><xf numFmtId="14"/><xf numFmtId="164"/><xf numFmtId="165"/>
        <xf numFmtId="166"/><xf numFmtId="22"/><xf numFmtId="18"/>
      </cellXfs>
    </styleSheet>
    XML

  def xlsx(cells : String, workbook : String = "<workbook/>", parts = {} of String => String) : String
    sheet = "<worksheet><sheetData><row r=\"1\">#{cells}</row></sheetData></worksheet>"
    files = {"xl/workbook.xml" => workbook, "xl/styles.xml" => STYLES, "xl/worksheets/sheet1.xml" => sheet}
    text_of(zip_of(files.merge(parts)), "a.xlsx").not_nil!
  end

  def value(serial, style) : String
    xlsx(%(<c r="A1" s="#{style}"><v>#{serial}</v></c>)).lines.last
  end

  def shape(text : String, placeholder : String? = nil) : String
    kind = placeholder ? %(<p:nvPr><p:ph type="#{placeholder}"/></p:nvPr>) : ""
    "<p:sp><p:nvSpPr>#{kind}</p:nvSpPr><p:txBody><a:p><a:r><a:t>#{text}</a:t></a:r></a:p></p:txBody></p:sp>"
  end

  def deck(notes : String) : String?
    parts = {
      "ppt/presentation.xml"            => "<p:presentation><p:sldIdLst><p:sldId r:id=\"rId1\"/></p:sldIdLst></p:presentation>",
      "ppt/_rels/presentation.xml.rels" => "<Relationships><Relationship Id=\"rId1\" Target=\"slides/slide1.xml\"/>" \
                                           "</Relationships>",
      "ppt/slides/slide1.xml"            => "<p:sld>#{shape("Revenue")}</p:sld>",
      "ppt/slides/_rels/slide1.xml.rels" => "<Relationships><Relationship Id=\"rId2\" " \
                                            "Type=\"http://x/relationships/notesSlide\" " \
                                            "Target=\"../notesSlides/notesSlide1.xml\"/></Relationships>",
      "ppt/notesSlides/notesSlide1.xml" => "<p:notes>#{notes}</p:notes>",
    }
    text_of(zip_of(parts), "a.pptx")
  end

  def run(content : String) : String
    "<w:r>#{content}</w:r>"
  end

  def paragraph(text : String, properties : String = "") : String
    "<w:p><w:pPr>#{properties}</w:pPr>#{run("<w:t>#{text}</w:t>")}</w:p>"
  end

  def style(name : String) : String
    %(<w:pStyle w:val="#{name}"/>)
  end

  def list(id, level = 0) : String
    %(<w:numPr><w:ilvl w:val="#{level}"/><w:numId w:val="#{id}"/></w:numPr>)
  end

  def word(body : String, styles : String? = nil, numbering : String? = nil) : String?
    parts = {"word/document.xml" => "<w:document><w:body>#{body}</w:body></w:document>"}
    parts["word/styles.xml"] = "<w:styles>#{styles}</w:styles>" if styles
    parts["word/numbering.xml"] = "<w:numbering>#{numbering}</w:numbering>" if numbering
    text_of(zip_of(parts), "a.docx")
  end

  def paragraph_style(id : String, *children : String) : String
    %(<w:style w:type="paragraph" w:styleId="#{id}">#{children.join}</w:style>)
  end

  def named(name : String) : String
    %(<w:name w:val="#{name}"/>)
  end

  def based_on(id : String) : String
    %(<w:basedOn w:val="#{id}"/>)
  end

  def outline(level) : String
    %(<w:pPr><w:outlineLvl w:val="#{level}"/></w:pPr>)
  end

  NUMBERING = <<-XML
    <w:abstractNum w:abstractNumId="0">
      <w:lvl w:ilvl="0"><w:start w:val="1"/><w:numFmt w:val="bullet"/></w:lvl>
      <w:lvl w:ilvl="1"><w:start w:val="1"/><w:numFmt w:val="bullet"/></w:lvl>
    </w:abstractNum>
    <w:abstractNum w:abstractNumId="1">
      <w:lvl w:ilvl="0"><w:start w:val="1"/><w:numFmt w:val="decimal"/></w:lvl>
      <w:lvl w:ilvl="1"><w:start w:val="1"/><w:numFmt w:val="lowerLetter"/></w:lvl>
    </w:abstractNum>
    <w:abstractNum w:abstractNumId="2">
      <w:lvl w:ilvl="0"><w:start w:val="5"/><w:numFmt w:val="decimal"/></w:lvl>
    </w:abstractNum>
    <w:abstractNum w:abstractNumId="3">
      <w:lvl w:ilvl="0"><w:start w:val="1"/><w:numFmt w:val="none"/></w:lvl>
    </w:abstractNum>
    <w:num w:numId="1"><w:abstractNumId w:val="0"/></w:num>
    <w:num w:numId="2"><w:abstractNumId w:val="1"/></w:num>
    <w:num w:numId="3"><w:abstractNumId w:val="1"/></w:num>
    <w:num w:numId="4"><w:abstractNumId w:val="1"/>
      <w:lvlOverride w:ilvl="0"><w:startOverride w:val="1"/></w:lvlOverride></w:num>
    <w:num w:numId="5"><w:abstractNumId w:val="2"/></w:num>
    <w:num w:numId="6"><w:abstractNumId w:val="3"/></w:num>
    XML

  # Paragraphs in lists: each item is a text, a list id, and an optional
  # level.
  def lines(*items : Tuple) : String?
    word(items.map { |item| paragraph(item[0].to_s, list(item[1], item[2]? || 0)) }.join, numbering: NUMBERING)
  end

  def cell(*texts : String) : String
    "<w:tc><w:tcPr/>#{texts.map { |text| "<w:p>#{run("<w:t>#{text}</w:t>")}</w:p>" }.join}</w:tc>"
  end
end

describe CrystalLLM::FileStore::Converters::Office do
  describe "Zip64 archives" do
    paragraph = "<w:p><w:r><w:t>x</w:t></w:r></w:p>"

    it "reads the sizes from the Zip64 extra field" do
      OfficeSpec.docx(paragraph, zip64: true).should eq("x")
    end

    it "reads the Zip64 end of central directory" do
      OfficeSpec.docx(paragraph, zip64_directory: true).should eq("x")
      OfficeSpec.docx(paragraph, zip64: true, zip64_directory: true).should eq("x")
    end

    it "keeps its limit against the real size, whatever the entry declares" do
      OfficeSpec.with_max_size(200) do
        OfficeSpec.docx(paragraph * 100, zip64: true, declared: 10_i64**15).should be_nil
        OfficeSpec.docx(paragraph, zip64: true, declared: 10_i64**15).should eq("x")
      end
    end

    it "refuses a part cut off before its deflate stream ends" do
      bytes = OfficeSpec.zip_of({"word/document.xml" => paragraph * 100}).dup
      position = OfficeSpec.rindex(bytes, "word/document.xml") - 26
      size = IO::ByteFormat::LittleEndian.decode(UInt32, bytes[position, 4])
      IO::ByteFormat::LittleEndian.encode(size - 2, bytes[position, 4])

      OfficeSpec.text_of(bytes, "a.docx").should be_nil
    end

    it "refuses a part that inflates past the size it declares" do
      OfficeSpec.docx(paragraph, zip64: true, declared: 5_i64).should be_nil
    end
  end

  it "finds parts through a relationship id under any prefix, in either quote" do
    sheets = %(<sheet name="B" ns1:id='rId2'/><sheet name="A" ns1:id="rId1"/>)
    files = {"xl/workbook.xml"            => "<workbook><sheets>#{sheets}</sheets></workbook>",
             "xl/_rels/workbook.xml.rels" => "<Relationships>" \
                                             "<Relationship Id=\"rId1\" Target=\"worksheets/sheet1.xml\"/>" \
                                             "<Relationship Id=\"rId2\" Target=\"worksheets/sheet2.xml\"/>" \
                                             "</Relationships>",
             "xl/worksheets/sheet1.xml" => "<worksheet><sheetData/></worksheet>",
             "xl/worksheets/sheet2.xml" => "<worksheet><sheetData/></worksheet>"}

    OfficeSpec.text_of(OfficeSpec.zip_of(files), "a.xlsx").should eq("## B\n\n## A")
  end

  describe "entry names with backslashes" do
    it "finds the parts of an archive written with them" do
      parts = {"xl\\workbook.xml"             => "<workbook><sheets><sheet name=\"Data\" r:id=\"rId1\"/></sheets></workbook>",
               "xl\\_rels\\workbook.xml.rels" => "<Relationships><Relationship Id=\"rId1\" " \
                                                 "Target=\"worksheets\\sheet1.xml\"/></Relationships>",
               "xl\\worksheets\\sheet1.xml" => "<worksheet><sheetData><row r=\"1\"><c r=\"A1\"><v>7</v></c></row>" \
                                               "</sheetData></worksheet>"}

      OfficeSpec.text_of(OfficeSpec.zip_of(parts), "a.xlsx").should eq("## Data\n7")
    end

    it "prefers the exact name when another normalizes to it, in either order" do
      exact = "<w:p><w:r><w:t>exact</w:t></w:r></w:p>"
      alias_ = "<w:p><w:r><w:t>alias</w:t></w:r></w:p>"

      OfficeSpec.text_of(OfficeSpec.zip_of({"word/document.xml" => exact, "word\\document.xml" => alias_}), "a.docx")
        .should eq("exact")
      OfficeSpec.text_of(OfficeSpec.zip_of({"word\\document.xml" => alias_, "word/document.xml" => exact}), "a.docx")
        .should eq("exact")
    end

    it "never lets a climbing name stand in for a part" do
      document = "<w:document><w:body><w:p><w:r><w:t>x</w:t></w:r></w:p></w:body></w:document>"

      OfficeSpec.text_of(OfficeSpec.zip_of({"..\\..\\word\\document.xml" => document}), "a.docx").should be_nil
      OfficeSpec.text_of(OfficeSpec.zip_of({"word\\..\\word\\document.xml" => document}), "a.docx").should be_nil
    end

    it "finds nothing but its own entries through a climbing target" do
      parts = {"xl/workbook.xml"            => "<workbook><sheets><sheet name=\"A\" r:id=\"rId1\"/></sheets></workbook>",
               "xl/_rels/workbook.xml.rels" => "<Relationships><Relationship Id=\"rId1\" " \
                                               "Target=\"..\\..\\..\\etc\\passwd\"/></Relationships>"}

      OfficeSpec.text_of(OfficeSpec.zip_of(parts), "a.xlsx").should be_nil
    end
  end

  describe "hostile files" do
    it "reads nothing from a relationship target holding a NUL" do
      parts = {"xl/workbook.xml"            => "<workbook><sheets><sheet name=\"A\" r:id=\"rId1\"/></sheets></workbook>",
               "xl/_rels/workbook.xml.rels" => %(<Relationships><Relationship Id="rId1" Target="a\0b"/>) +
                                               "</Relationships>"}

      log = capture_log { OfficeSpec.text_of(OfficeSpec.zip_of(parts), "a.xlsx").should be_nil }
      log.should_not contain("Could not read an Office file")
    end

    it "reads unclosed tags in linear time" do
      log = capture_log do
        OfficeSpec.docx("<w:p><w:r><w:t>first</w:t></w:r></w:p>#{"<w:p>" * 1_000_000}").should eq("first")
        rows = "<row r=\"1\"><c r=\"A1\"><v>7</v></c></row>#{"<row><c>" * 1_000_000}"
        sheet = "<worksheet><sheetData>#{rows}</sheetData></worksheet>"
        OfficeSpec.text_of(OfficeSpec.zip_of({"xl/worksheets/sheet1.xml" => sheet}), "a.xlsx").should eq("## Sheet 1\n7")
      end
      log.should_not contain("Could not read an Office file")
    end

    it "never expands a DOCTYPE entity, and reads the reference as text" do
      entities = (1..9).map { |number| %(<!ENTITY lol#{number} "#{"&lol#{number - 1};" * 10}">) }.join
      subset = %(<!DOCTYPE lolz [<!ENTITY lol0 "lol">#{entities}]>)
      bomb = "#{subset}<w:document><w:body><w:p><w:r><w:t>&lol9;</w:t></w:r></w:p></w:body></w:document>"

      OfficeSpec.text_of(OfficeSpec.zip_of({"word/document.xml" => bomb}), "a.docx").should eq("&lol9;")
    end
  end

  describe "Excel" do
    it "reads date cells as dates, from built-in and custom formats" do
      OfficeSpec.value(46_112, 1).should eq("2026-03-31")
      OfficeSpec.value(46_112, 2).should eq("2026-03-31")
    end

    it "leaves numbers whose format only mentions a date letter in quotes, and durations" do
      OfficeSpec.value(46_112, 0).should eq("46112")
      OfficeSpec.value(46_112, 3).should eq("46112")
      OfficeSpec.value(1.5, 4).should eq("1.5")
    end

    it "reads times and dates with times" do
      OfficeSpec.value(46_112.5, 5).should eq("2026-03-31 12:00:00")
      OfficeSpec.value(0.5, 6).should eq("12:00:00")
    end

    it "keeps Excel's fictitious 1900-02-29 and the days around it" do
      OfficeSpec.value(59, 1).should eq("1900-02-28")
      OfficeSpec.value(60, 1).should eq("1900-02-29")
      OfficeSpec.value(61, 1).should eq("1900-03-01")
    end

    it "leaves a value no date can have" do
      OfficeSpec.value(-1, 1).should eq("-1")
      OfficeSpec.value(99_999_999, 1).should eq("99999999")
    end

    it "uses the 1904 date system when the workbook sets it" do
      text = OfficeSpec.xlsx(%(<c r="A1" s="1"><v>44650</v></c>), workbook: %(<workbook><workbookPr date1904="1"/></workbook>))

      text.lines.last.should eq("2026-03-31")
    end

    it "reads booleans as TRUE and FALSE" do
      OfficeSpec.xlsx(%(<c r="A1" t="b"><v>1</v></c><c r="B1" t="b"><v>0</v></c>)).lines.last.should eq("TRUE\tFALSE")
    end

    it "drops a blank row" do
      sheet = %(<worksheet><sheetData><row r="1"><c r="A1"><v>1</v></c></row>) +
              %(<row r="2"><c r="A2" s="1"/><c r="B2" s="1"/></row><row r="3"><c r="A3"><v>3</v></c></row>) +
              "</sheetData></worksheet>"

      OfficeSpec.text_of(OfficeSpec.zip_of({"xl/worksheets/sheet1.xml" => sheet}), "a.xlsx").should eq("## Sheet 1\n1\n3")
    end

    it "keeps cells in their columns, and ignores a reference past the last one" do
      OfficeSpec.xlsx(%(<c r="A1"><v>1</v></c><c r="C1"><v>3</v></c>)).lines.last.should eq("1\t\t3")
      OfficeSpec.xlsx(%(<c r="XFE1"><v>1</v></c>)).lines.last.should eq("1")
      OfficeSpec.xlsx(%(<c r="XFD1"><v>1</v></c>)).lines.last.size.should eq(16_384)
    end

    it "leaves out phonetic hints and formulas" do
      strings = "<sst><si><t>東京</t><rPh sb=\"0\" eb=\"2\"><t>トウキョウ</t></rPh></si></sst>"
      cells = %(<c r="A1" t="s"><v>0</v></c><c r="B1"><f>1+1</f><v>2</v></c>)

      OfficeSpec.xlsx(cells, parts: {"xl/sharedStrings.xml" => strings}).lines.last.should eq("東京\t2")
    end
  end

  describe "PowerPoint" do
    it "reads speaker notes, marked as notes, without the slide number" do
      OfficeSpec.deck(OfficeSpec.shape("Say the number", "body") + OfficeSpec.shape("7", "sldNum"))
        .should eq("## Slide 1\n\nRevenue\n\nSpeaker notes:\nSay the number")
    end

    it "keeps a line break that carries run properties" do
      paragraph = "<a:p><a:r><a:t>One</a:t></a:r><a:br><a:rPr lang=\"en-US\"/></a:br><a:r><a:t>Two</a:t></a:r></a:p>"

      OfficeSpec.deck("<p:sp><p:txBody>#{paragraph}</p:txBody></p:sp>").not_nil!.should end_with("Speaker notes:\nOne\nTwo")
    end

    it "adds no notes section when the notes are empty" do
      OfficeSpec.deck(OfficeSpec.shape("7", "sldNum")).should eq("## Slide 1\n\nRevenue")
    end
  end

  describe "Word" do
    describe "headings" do
      it "renders the six heading styles as Markdown headings" do
        styles = (1..6).map { |level| OfficeSpec.paragraph_style("H#{level}", OfficeSpec.named("heading #{level}")) }.join

        OfficeSpec.word((1..6).map { |level| OfficeSpec.paragraph("T#{level}", OfficeSpec.style("H#{level}")) }.join,
          styles: styles).should eq("# T1\n## T2\n### T3\n#### T4\n##### T5\n###### T6")
      end

      it "reads a localized style by its outline level, and a custom one through basedOn" do
        styles = OfficeSpec.paragraph_style("berschrift1", OfficeSpec.named("Überschrift 1"), OfficeSpec.outline(0)) +
                 OfficeSpec.paragraph_style("Report", OfficeSpec.named("Report Title"), OfficeSpec.based_on("berschrift1")) +
                 OfficeSpec.paragraph_style("Deep", OfficeSpec.named("Deep"), OfficeSpec.based_on("H2")) +
                 OfficeSpec.paragraph_style("H2", OfficeSpec.named("heading 2"))

        OfficeSpec.word(OfficeSpec.paragraph("A", OfficeSpec.style("berschrift1")) +
                        OfficeSpec.paragraph("B", OfficeSpec.style("Report")) +
                        OfficeSpec.paragraph("C", OfficeSpec.style("Deep")), styles: styles).should eq("# A\n# B\n## C")
      end

      it "lets a nearer style turn a heading off with the body text level" do
        styles = OfficeSpec.paragraph_style("H1", OfficeSpec.named("heading 1"), OfficeSpec.outline(0)) +
                 OfficeSpec.paragraph_style("Quiet", OfficeSpec.named("Quiet"), OfficeSpec.based_on("H1"), OfficeSpec.outline(9))

        OfficeSpec.word(OfficeSpec.paragraph("A", OfficeSpec.style("Quiet")), styles: styles).should eq("A")
      end

      it "reads a paragraph's own outline level first" do
        styles = OfficeSpec.paragraph_style("H1", OfficeSpec.named("heading 1"), OfficeSpec.outline(0))

        OfficeSpec.word(OfficeSpec.paragraph("A", %(<w:outlineLvl w:val="2"/>)) +
                        OfficeSpec.paragraph("B", "#{OfficeSpec.style("H1")}<w:outlineLvl w:val=\"9\"/>"), styles: styles)
          .should eq("### A\nB")
      end

      it "skips the marker and the line for a heading with only whitespace" do
        styles = OfficeSpec.paragraph_style("H1", OfficeSpec.named("heading 1"))
        body = OfficeSpec.paragraph(" \t", OfficeSpec.style("H1")) + OfficeSpec.paragraph(" ", OfficeSpec.style("H1")) +
               OfficeSpec.paragraph("Real", OfficeSpec.style("H1"))

        OfficeSpec.word(body, styles: styles).should eq("# Real")
      end

      it "keeps the Title style plain, as it has no outline level in Word" do
        styles = OfficeSpec.paragraph_style("Title", OfficeSpec.named("Title")) +
                 OfficeSpec.paragraph_style("Cover", OfficeSpec.named("Cover"), OfficeSpec.based_on("Title"), OfficeSpec.outline(0))

        OfficeSpec.word(OfficeSpec.paragraph("Report", OfficeSpec.style("Title")) +
                        OfficeSpec.paragraph("Cover", OfficeSpec.style("Cover")), styles: styles).should eq("Report\n# Cover")
      end

      it "leaves levels past six, and a heading in a table cell, as plain text" do
        styles = OfficeSpec.paragraph_style("H7", OfficeSpec.named("heading 7")) +
                 OfficeSpec.paragraph_style("H1", OfficeSpec.named("heading 1"))
        cell = "<w:tbl><w:tr><w:tc>#{OfficeSpec.paragraph("In a cell", OfficeSpec.style("H1"))}</w:tc></w:tr></w:tbl>"

        OfficeSpec.word(OfficeSpec.paragraph("Seven", OfficeSpec.style("H7")) +
                        OfficeSpec.paragraph("Too", %(<w:outlineLvl w:val="7"/>)) + cell, styles: styles)
          .should eq("Seven\nToo\nIn a cell")
      end

      it "survives a basedOn cycle" do
        styles = OfficeSpec.paragraph_style("A", OfficeSpec.based_on("B")) + OfficeSpec.paragraph_style("B", OfficeSpec.based_on("A"))

        OfficeSpec.word(OfficeSpec.paragraph("Loop", OfficeSpec.style("A")), styles: styles).should eq("Loop")
      end

      it "reads plain lines without styles, with broken ones, and with an unknown style" do
        OfficeSpec.word(OfficeSpec.paragraph("A", OfficeSpec.style("H1"))).should eq("A")
        OfficeSpec.word(OfficeSpec.paragraph("A", OfficeSpec.style("H1")), styles: "<w:style w:styleId=").should eq("A")
        OfficeSpec.word(OfficeSpec.paragraph("A", OfficeSpec.style("Nope")),
          styles: OfficeSpec.paragraph_style("H1", OfficeSpec.named("heading 1"))).should eq("A")
      end

      it "reads the document when its styles are too large to read" do
        OfficeSpec.with_max_size(1_000) do
          styles = OfficeSpec.paragraph_style("H1", OfficeSpec.named("heading 1")) * 100

          OfficeSpec.word(OfficeSpec.paragraph("A", OfficeSpec.style("H1")), styles: styles).should eq("A")
        end
      end
    end

    describe "lists" do
      it "marks bullets and nests them by level" do
        OfficeSpec.lines({"One", 1}, {"Under", 1, 1}, {"Two", 1}).should eq("- One\n  - Under\n- Two")
      end

      it "counts a numbered list, and starts where the level says" do
        OfficeSpec.lines({"A", 2}, {"B", 2}, {"C", 2}).should eq("1. A\n2. B\n3. C")
        OfficeSpec.lines({"A", 5}, {"B", 5}).should eq("5. A\n6. B")
      end

      it "restarts a level after a shallower one, and carries on the shallower count" do
        OfficeSpec.lines({"A", 2}, {"a", 2, 1}, {"b", 2, 1}, {"B", 2}, {"c", 2, 1})
          .should eq("1. A\n  1. a\n  2. b\n2. B\n  1. c")
      end

      it "continues across lists that share a definition, and restarts where one overrides the start" do
        OfficeSpec.lines({"A", 2}, {"B", 3}).should eq("1. A\n2. B")
        OfficeSpec.lines({"A", 2}, {"B", 4}, {"C", 4}).should eq("1. A\n1. B\n2. C")
      end

      it "counts an item with only whitespace, without a marker or a line for it" do
        body = OfficeSpec.paragraph("A", OfficeSpec.list(2)) + OfficeSpec.paragraph(" ", OfficeSpec.list(2)) +
               OfficeSpec.paragraph("B", OfficeSpec.list(2))

        OfficeSpec.word(body, numbering: OfficeSpec::NUMBERING).should eq("1. A\n3. B")
      end

      it "keeps the marker for the text after whitespace and a text box, counting once" do
        box = "<w:txbxContent>#{OfficeSpec.paragraph("Box")}</w:txbxContent>"
        item = "<w:p><w:pPr>#{OfficeSpec.list(2)}</w:pPr>#{OfficeSpec.run("<w:t> </w:t>")}#{OfficeSpec.run(box)}" \
               "#{OfficeSpec.run("<w:t>After</w:t>")}</w:p>"

        OfficeSpec.word(item + OfficeSpec.paragraph("Next", OfficeSpec.list(2)), numbering: OfficeSpec::NUMBERING)
          .should eq("Box\n1. After\n2. Next")
      end

      it "keeps counting through text between the items" do
        body = OfficeSpec.paragraph("A", OfficeSpec.list(2)) + OfficeSpec.paragraph("Between") +
               OfficeSpec.paragraph("B", OfficeSpec.list(2))

        OfficeSpec.word(body, numbering: OfficeSpec::NUMBERING).should eq("1. A\nBetween\n2. B")
      end

      it "counts an empty item without a line for it" do
        body = "#{OfficeSpec.paragraph("A", OfficeSpec.list(2))}<w:p><w:pPr>#{OfficeSpec.list(2)}</w:pPr></w:p>" \
               "#{OfficeSpec.paragraph("B", OfficeSpec.list(2))}"

        OfficeSpec.word(body, numbering: OfficeSpec::NUMBERING).should eq("1. A\n3. B")
      end

      it "marks nothing for no list, a level that shows no number, or an unknown list" do
        OfficeSpec.lines({"A", 0}).should eq("A")
        OfficeSpec.lines({"A", 6}).should eq("A")
        OfficeSpec.lines({"A", 99}).should eq("A")
        OfficeSpec.lines({"A", 1, 7}).should eq("A")
      end

      it "reads a list a style gives, and lets the paragraph turn it off" do
        styles = %(<w:style w:type="paragraph" w:styleId="LB"><w:pPr><w:numPr><w:numId w:val="1"/></w:numPr>) +
                 "</w:pPr></w:style>"
        body = OfficeSpec.paragraph("A", OfficeSpec.style("LB")) +
               OfficeSpec.paragraph("B", OfficeSpec.style("LB") + OfficeSpec.list(0))

        OfficeSpec.word(body, styles: styles, numbering: OfficeSpec::NUMBERING).should eq("- A\nB")
      end

      it "leaves out markers in a table cell, while the count goes on" do
        cell = "<w:tbl><w:tr><w:tc>#{OfficeSpec.paragraph("In", OfficeSpec.list(2))}</w:tc></w:tr></w:tbl>"

        OfficeSpec.word(OfficeSpec.paragraph("A", OfficeSpec.list(2)) + cell + OfficeSpec.paragraph("B", OfficeSpec.list(2)),
          numbering: OfficeSpec::NUMBERING).should eq("1. A\nIn\n3. B")
      end

      it "bounds nesting at the levels the format has" do
        deep = %(<w:abstractNum w:abstractNumId="0"><w:lvl w:ilvl="999999999"><w:numFmt w:val="bullet"/></w:lvl>) +
               %(</w:abstractNum><w:num w:numId="1"><w:abstractNumId w:val="0"/></w:num>)

        OfficeSpec.word(OfficeSpec.paragraph("A", OfficeSpec.list(1, 999_999_999)), numbering: deep).should eq("A")
      end

      it "reads plain lines without numbering, and with broken numbering" do
        OfficeSpec.word(OfficeSpec.paragraph("A", OfficeSpec.list(1))).should eq("A")
        OfficeSpec.word(OfficeSpec.paragraph("A", OfficeSpec.list(1)), numbering: "<w:abstractNum").should eq("A")
      end

      it "marks a text box paragraph once, ahead of the text before the box" do
        box = "<w:txbxContent>#{OfficeSpec.paragraph("Box")}</w:txbxContent>"
        body = "<w:p><w:pPr>#{OfficeSpec.list(1)}</w:pPr>#{OfficeSpec.run("<w:t>Before</w:t>")}#{OfficeSpec.run(box)}" \
               "#{OfficeSpec.run("<w:t>After</w:t>")}</w:p>"

        OfficeSpec.word(body, numbering: OfficeSpec::NUMBERING).should eq("- Before\nBox\nAfter")
      end
    end

    it "leaves structure out of a PowerPoint slide" do
      slide = "<p:sld><p:sp><p:txBody><a:p><a:pPr lvl=\"1\"><a:buChar char=\"x\"/></a:pPr><a:r><a:t>Point</a:t></a:r>" \
              "</a:p></p:txBody></p:sp></p:sld>"

      OfficeSpec.text_of(OfficeSpec.zip_of({"ppt/slides/slide1.xml" => slide}), "a.pptx").should eq("## Slide 1\n\nPoint")
    end

    it "reads tabs and line breaks" do
      paragraph = "<w:p>#{OfficeSpec.run("<w:t>Name</w:t><w:tab/><w:t>Value</w:t><w:br/><w:t>Next</w:t>")}</w:p>"

      OfficeSpec.docx(paragraph).should eq("Name\tValue\nNext")
    end

    it "leaves out the tab stops a paragraph defines" do
      paragraph = "<w:p><w:pPr><w:tabs><w:tab w:val=\"left\" w:pos=\"720\"/></w:tabs></w:pPr>" \
                  "#{OfficeSpec.run("<w:t>One</w:t>")}</w:p>"

      OfficeSpec.docx(paragraph).should eq("One")
    end

    it "keeps the cells of a table row on one line, between its paragraphs" do
      header = "<w:tr>#{OfficeSpec.cell("Name")}#{OfficeSpec.cell("Age")}</w:tr>"
      table = "<w:tbl><w:tblPr/>#{header}<w:tr>#{OfficeSpec.cell("Ada")}#{OfficeSpec.cell("36")}</w:tr></w:tbl>"

      OfficeSpec.docx("<w:p>#{OfficeSpec.run("<w:t>Before</w:t>")}</w:p>#{table}<w:p>#{OfficeSpec.run("<w:t>After</w:t>")}</w:p>")
        .should eq("Before\nName\tAge\nAda\t36\nAfter")
    end

    it "keeps a row on one line whatever its cells hold, and empty cells in place" do
      break_in_cell = "<w:tc><w:p>#{OfficeSpec.run("<w:t>a</w:t><w:br/><w:t>b</w:t>")}</w:p></w:tc>"
      table = "<w:tbl><w:tr>#{OfficeSpec.cell("one", "two")}<w:tc><w:p/></w:tc>#{break_in_cell}</w:tr></w:tbl>"

      OfficeSpec.docx(table).should eq("one two\t\ta b")
    end

    it "flattens a nested table into its cell" do
      inner = "<w:tbl><w:tr>#{OfficeSpec.cell("x")}#{OfficeSpec.cell("y")}</w:tr></w:tbl>"
      table = "<w:tbl><w:tr><w:tc>#{inner}<w:p/></w:tc>#{OfficeSpec.cell("z")}</w:tr></w:tbl>"

      OfficeSpec.docx(table).should eq("x y\tz")
    end

    it "keeps a text box between the text around it" do
      box = "<w:txbxContent><w:p>#{OfficeSpec.run("<w:t>Box</w:t>")}</w:p></w:txbxContent>"

      OfficeSpec.docx("<w:p>#{OfficeSpec.run("<w:t>Before</w:t>")}#{OfficeSpec.run(box)}#{OfficeSpec.run("<w:t>After</w:t>")}</w:p>")
        .should eq("Before\nBox\nAfter")
    end

    it "reads a text box once, not again from its fallback" do
      box = "<mc:AlternateContent><mc:Choice><w:txbxContent><w:p><w:r><w:t>Box</w:t></w:r></w:p></w:txbxContent>" \
            "</mc:Choice><mc:Fallback><w:p><w:r><w:t>Box</w:t></w:r></w:p></mc:Fallback></mc:AlternateContent>"

      OfficeSpec.docx(box).should eq("Box")
    end
  end
end
