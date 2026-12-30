# Crystal-only: Files::MimeType (lib/ruby_llm/files/mime_type.rb @ ruby_llm 2.3.0 has no spec upstream).
# `for` replaces marcel: stdlib MIME (by filename) + a magic-byte sniffer.

require "../spec_helper"

describe CrystalLLM::Files::MimeType do
  it "recognises media families by prefix" do
    CrystalLLM::Files::MimeType.image?("image/png").should be_true
    CrystalLLM::Files::MimeType.image?("application/pdf").should be_false
    CrystalLLM::Files::MimeType.video?("video/mp4").should be_true
    CrystalLLM::Files::MimeType.audio?("audio/mpeg").should be_true
    CrystalLLM::Files::MimeType.pdf?("application/pdf").should be_true
    CrystalLLM::Files::MimeType.pdf?("image/png").should be_false
  end

  describe ".text?" do
    it "matches text/* and structured-suffix and listed application types" do
      CrystalLLM::Files::MimeType.text?("text/plain").should be_true
      CrystalLLM::Files::MimeType.text?("application/ld+json").should be_true
      CrystalLLM::Files::MimeType.text?("application/json").should be_true
      CrystalLLM::Files::MimeType.text?("application/yaml").should be_true
      CrystalLLM::Files::MimeType.text?("image/png").should be_false
    end
  end

  describe ".document?" do
    it "matches office/opendocument types but never pdf or text" do
      CrystalLLM::Files::MimeType.document?("application/msword").should be_true
      CrystalLLM::Files::MimeType.document?(
        "application/vnd.openxmlformats-officedocument.wordprocessingml.document"
      ).should be_true
      CrystalLLM::Files::MimeType.document?("application/pdf").should be_false
      CrystalLLM::Files::MimeType.document?("text/plain").should be_false
    end
  end

  describe ".for" do
    it "knows source files by their extension as text" do
      %w[lib/fib.py app.rb main.go config.yml run.sh query.sql].each do |name|
        type = CrystalLLM::Files::MimeType.for("x = 1\n".to_slice, name)

        CrystalLLM::Files::MimeType.text?(type).should be_true, "#{name} is #{type}"
      end
    end

    it "sniffs common formats by magic bytes" do
      png = Bytes[0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00]
      CrystalLLM::Files::MimeType.for(png).should eq("image/png")

      jpeg = Bytes[0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10]
      CrystalLLM::Files::MimeType.for(jpeg).should eq("image/jpeg")

      pdf = "%PDF-1.7\n".to_slice
      CrystalLLM::Files::MimeType.for(pdf).should eq("application/pdf")
    end

    it "falls back to the filename extension" do
      CrystalLLM::Files::MimeType.for(name: "report.png").should eq("image/png")
    end

    it "uses the declared type, then octet-stream, as last resorts" do
      CrystalLLM::Files::MimeType.for(declared_type: "audio/ogg").should eq("audio/ogg")
      CrystalLLM::Files::MimeType.for(Bytes[0x00, 0x01, 0x02]).should eq("application/octet-stream")
    end

    it "honours precedence: magic bytes beat filename beat declared type" do
      png = Bytes[0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
      CrystalLLM::Files::MimeType.for(png, name: "notes.txt", declared_type: "text/plain").should eq("image/png")
      CrystalLLM::Files::MimeType.for(name: "logo.png", declared_type: "text/plain").should eq("image/png")
    end

    it "sniffs GIF and WEBP headers" do
      CrystalLLM::Files::MimeType.for("GIF89a".to_slice).should eq("image/gif")
      webp = Bytes[0x52, 0x49, 0x46, 0x46, 0, 0, 0, 0, 0x57, 0x45, 0x42, 0x50]
      CrystalLLM::Files::MimeType.for(webp).should eq("image/webp")
    end

    # ruby_llm 1.16.0 / 329cfe4f: Bedrock/Perplexity's "keeps text file formats as
    # text blocks" specs attach a `.md` file and expect it to classify as text.
    # Crystal's stdlib `MIME` DB (unlike upstream's marcel) doesn't map ".md", so
    # this port needs its own small extension fallback for markdown to match.
    it "falls back to text/markdown for a .md filename stdlib MIME doesn't know" do
      CrystalLLM::Files::MimeType.for(name: "notes.md").should eq("text/markdown")
      CrystalLLM::Files::MimeType.text?(CrystalLLM::Files::MimeType.for(name: "notes.md")).should be_true
    end
  end
end
