# ported from spec/ruby_llm/protocols/anthropic/media_spec.rb @ ruby_llm 2.3.0
require "../anthropic_helper"

private alias Media = CrystalLLM::Protocols::Anthropic::Media

private def j(text : String) : JSON::Any
  AnthropicSpec.j(text)
end

private PDF  = AnthropicSpec.fixture("sample.pdf")
private TEXT = AnthropicSpec.fixture("ruby.txt")

describe CrystalLLM::Protocols::Anthropic::Media do
  describe ".render_content" do
    it "serializes text with attachments into Anthropic blocks" do
      blocks = Media.render_content("Summarize this", CrystalLLM::Attachment.wrap(PDF))

      blocks.first.should eq(j(%({"type": "text", "text": "Summarize this"})))
      document = blocks.find! { |block| block["type"] == "document" }
      document["source"]["type"].should eq("base64")
      document["source"]["media_type"].should eq("application/pdf")
      document["source"]["data"].as_s.should eq(Base64.strict_encode(File.read(PDF)))
    end

    it "makes PDFs and text files citable documents only when citations are on" do
      plain = Media.render_content(nil, CrystalLLM::Attachment.wrap([PDF, TEXT]))
      cited = Media.render_content(nil, CrystalLLM::Attachment.wrap([PDF, TEXT]), citations: true)

      plain.map(&.["type"].as_s).should eq(%w[document text])
      plain.first.as_h.has_key?("citations").should be_false
      cited.map(&.as_h.select("type", "title", "citations")).should eq([
        j(%({"type": "document", "title": "sample.pdf", "citations": {"enabled": true}})).as_h,
        j(%({"type": "document", "title": "ruby.txt", "citations": {"enabled": true}})).as_h,
      ])
      cited.last["source"].should eq(
        j(%({"type": "text", "media_type": "text/plain", "data": #{File.read(TEXT).to_json}})))
    end

    it "skips empty content rather than rendering an empty text block" do
      attachments = CrystalLLM::Attachment.wrap(PDF)

      Media.render_content("", attachments).map(&.["type"].as_s).should eq(%w[document])
      Media.render_content("").should be_empty
    end

    it "raises an actionable error for unsupported Office documents" do
      attachment = CrystalLLM::Attachment.new(IO::Memory.new("docx bytes"), filename: "proposal.docx")

      expect_raises(CrystalLLM::UnsupportedAttachmentError,
        /Unsupported attachment type: application\/vnd.openxmlformats-officedocument.wordprocessingml.document/) do
        Media.render_content("Summarize this file", [attachment])
      end
      Media.supported_attachment?(attachment).should be_false
    end

    it "sends an image as its bytes, or as its URL" do
      inline = Media.render_content(nil, CrystalLLM::Attachment.wrap(AnthropicSpec.fixture("ruby.png")))
      linked = Media.render_content(nil, CrystalLLM::Attachment.wrap("https://example.com/ruby.png"))
      pdf = Media.render_content(nil, CrystalLLM::Attachment.wrap("https://example.com/paper.pdf"))

      inline.first["source"]["type"].should eq("base64")
      inline.first["source"]["media_type"].should eq("image/png")
      linked.first.should eq(j(%({"type": "image", "source": {"type": "url",
                                  "url": "https://example.com/ruby.png"}})))
      pdf.first.should eq(j(%({"type": "document", "source": {"type": "url",
                               "url": "https://example.com/paper.pdf"}})))
    end

    it "formats provider-managed PDFs as document file sources" do
      file = CrystalLLM::UploadedFile.new(id: "file_123", filename: "proposal.pdf", mime_type: "application/pdf")

      blocks = Media.render_content("Summarize this", CrystalLLM::Attachment.wrap(file), citations: true)

      blocks[1].should eq(j(%({"type": "document", "source": {"type": "file", "file_id": "file_123"},
                               "title": "proposal.pdf", "citations": {"enabled": true}})))
    end

    it "formats provider-managed images as image file sources" do
      file = CrystalLLM::UploadedFile.new(id: "file_456", filename: "chart.png", mime_type: "image/png")

      blocks = Media.render_content("Describe this", CrystalLLM::Attachment.wrap(file))

      blocks[1].should eq(j(%({"type": "image", "source": {"type": "file", "file_id": "file_456"}})))
    end
  end
end
