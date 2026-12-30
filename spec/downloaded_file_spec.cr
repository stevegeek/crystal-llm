# ported from spec/ruby_llm/downloaded_file_spec.rb @ ruby_llm 2.3.0. The examples that download
# through a provider return with the providers.

require "./spec_helper"

private BODY = Bytes[0x00, 0xFF, 0x0D, 0x0A]

describe CrystalLLM::DownloadedFile do
  it "holds binary bytes and saves them" do
    file = CrystalLLM::DownloadedFile.new(BODY)

    file.to_blob.to_slice.should eq(BODY)
    path = File.tempname("downloaded_file", ".bin")
    begin
      file.save(path).should eq(path)
      File.read(path).to_slice.should eq(BODY)
    ensure
      File.delete?(path)
    end
  end

  it "keeps existing string operations" do
    body = "first line\nsecond line\n"
    file = CrystalLLM::DownloadedFile.new(body)

    file.should eq(body)
    file.should eq(CrystalLLM::DownloadedFile.new(body))
    file.hash.should eq(body.hash)
    file.to_s.should eq(body)
    "#{file}".should eq(body)
    file.bytes.should eq(body.bytes)
    file.lines.should eq(body.lines)
    file.bytesize.should eq(body.bytesize)
  end

  it "keeps downloaded content out of inspect" do
    file = CrystalLLM::DownloadedFile.new(BODY)

    file.inspect.should eq("#<CrystalLLM::DownloadedFile byte_size: 4>")
  end
end
