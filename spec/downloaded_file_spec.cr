# ported from spec/ruby_llm/downloaded_file_spec.rb @ ruby_llm 2.3.0.

require "./spec_helper"
require "./support/openai_provider"

private BODY = Bytes[0x00, 0xFF, 0x0D, 0x0A]

# A context whose OpenAI files come from a server that answers with BODY.
private def with_downloads(& : CrystalLLM::Context, Array(TransportSpec::Request) ->) : Nil
  CrystalLLM::Provider.register(:openai, CrystalLLM::Providers::OpenAI)
  reply = FakeLLM::Reply.new(body: String.new(BODY), content_type: "application/octet-stream")
  OpenAISpec.with_base([reply]) do |base, requests|
    context = CrystalLLM.context do |config|
      config.openai_api_key = "download-test-key"
      config.openai_api_base = "#{base}/v1"
      config.default_model = "gpt-5.6-luna"
    end
    yield context, requests
    requests.first.resource.should eq("/v1/files/file_123/content")
    requests.first.headers["Authorization"].should eq("Bearer download-test-key")
  end
end

describe CrystalLLM::DownloadedFile do
  it "downloads and saves binary bytes through the public API" do
    with_downloads do |context|
      file = CrystalLLM.download("file_123", provider: :openai, context: context)

      file.should be_a(CrystalLLM::DownloadedFile)
      file.to_blob.to_slice.should eq(BODY)
      path = File.tempname("report", ".bin")
      begin
        file.save(path).should eq(path)
        File.read(path).to_slice.should eq(BODY)
      ensure
        File.delete?(path)
      end
    end
  end

  it "uses the context default provider and keeps existing string operations" do
    with_downloads do |context|
      file = context.download("file_123")

      file.should eq(String.new(BODY))
      file.bytes.should eq(BODY.to_a)
      file.lines.should eq(String.new(BODY).lines)
    end
  end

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
