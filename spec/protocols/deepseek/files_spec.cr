# ported from spec/ruby_llm/protocols/deepseek/files_spec.rb @ ruby_llm 2.3.0
require "../../spec_helper"
require "../../support/compatible_providers"

# The protocol with its private seams callable.
private class DeepSeekFilesSpec < CrystalLLM::Protocols::DeepSeek::Files
  def upload_payload(attachment : CrystalLLM::Attachment, **options) : CrystalLLM::Transport::Multipart::Form
    render_upload_payload(attachment, **options)
  end

  def file_response(data : JSON::Any) : CrystalLLM::UploadedFile
    parse_file_response(data)
  end
end

private def provider(base : String? = nil) : CrystalLLM::Providers::DeepSeek
  CrystalLLM::Providers::DeepSeek.new(CompatSpec.config do |config|
    config.deepseek_api_key = "test"
    config.deepseek_api_base = base
  end)
end

private def protocol : DeepSeekFilesSpec
  DeepSeekFilesSpec.new(provider)
end

describe CrystalLLM::Protocols::DeepSeek::Files do
  it "uses image uploads with user_data and anchored expiry" do
    payload = protocol.upload_payload(CompatSpec.image, expires_in: 3600_i64)

    payload["purpose"].should eq("user_data")
    payload["expires_after"].should eq({"anchor" => "created_at", "seconds" => 3600_i64})
    payload["file"].as(CrystalLLM::Transport::Multipart::FilePart).original_filename.should eq("ruby.png")
    payload.keys.last.should eq("file")
    provider.files?.should be_true
  end

  it "leaves file types, sizes, and explicit purposes to DeepSeek" do
    text = CrystalLLM::Attachment.new(IO::Memory.new("Ruby"), filename: "ruby.txt")

    protocol.upload_payload(text, purpose: "batch")["purpose"].should eq("batch")
  end

  it "reports that stored images cannot be downloaded" do
    file = protocol.file_response(JSON.parse(%({"id": "file-api-image", "filename": "ruby.png", "bytes": 10})))

    file.downloadable.should be_false
    file.provider.should eq("deepseek")
    file.byte_size.should eq(10)
    expect_raises(CrystalLLM::Error, /does not support downloading/) { protocol.download(file.id) }
  end

  it "uploads and retrieves an image with an expiry" do
    stored = {id: "file-api-image", filename: "ruby.png", bytes: 10, purpose: "user_data",
              created_at: 1_760_000_000, expires_at: 1_760_003_600}
    CompatSpec.with_server(FakeLLM.json(stored)) do |base, requests|
      CrystalLLM::Provider.register(:deepseek, CrystalLLM::Providers::DeepSeek)
      deepseek = provider(base)

      file = deepseek.upload_file(CompatSpec.image, expires_in: 3600_i64)
      found = deepseek.find_file(file.id)

      requests.map { |request| {request.method, request.resource} }
        .should eq([{"POST", "/files"}, {"GET", "/files/file-api-image"}])
      requests.first.body[0, 400].should contain("user_data")
      file.id.should eq("file-api-image")
      file.mime_type.should eq("image/png")
      file.downloadable.should be_false
      found.filename.should eq("ruby.png")
      found.purpose.should eq("user_data")
      found.expires_at.not_nil!.should be > found.created_at.not_nil!
      expect_raises(CrystalLLM::Error, /does not support downloading/) { deepseek.download_file(file.id) }
    end
  end
end
