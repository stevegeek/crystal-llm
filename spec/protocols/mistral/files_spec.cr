# ported from the Mistral examples of spec/ruby_llm/protocols/files_spec.rb,
# files_provider_options_spec.rb and rejected_options_spec.rb @ ruby_llm 2.3.0.

require "../../spec_helper"
require "../../support/mistral_provider"

private FIXTURE = Path[__DIR__].parent.parent / "fixtures" / "ruby.txt"

# The names of the form fields of a multipart body, the file's included.
private def field_names(body : String) : Array(String)
  body.scan(/(?<!file)name="([^"]+)"/).map(&.[1])
end

private def protocol : MistralSpec::Files
  MistralSpec::Files.new(MistralSpec.provider)
end

describe CrystalLLM::Protocols::Mistral::Files do
  it "is the provider's files protocol" do
    CrystalLLM::Providers::Mistral.protocols["files"].should eq(CrystalLLM::Protocols::Mistral::Files)
    MistralSpec.provider.files?.should be_true
  end

  it "accepts purpose without requiring it" do
    payload = protocol.probe_render_upload_payload(CrystalLLM::Attachment.new(FIXTURE), purpose: "batch")

    payload["purpose"].should eq("batch")
    payload["file"].as(CrystalLLM::Transport::Multipart::FilePart).original_filename.should eq("ruby.txt")
    payload.has_key?("expiry").should be_false
    payload.keys.should eq(%w[purpose file])
  end

  it "translates expires_in to whole expiry hours, rounding up" do
    payload = protocol.probe_render_upload_payload(CrystalLLM::Attachment.new(FIXTURE), purpose: "batch",
      expires_in: 5400_i64)

    payload["expiry"].should eq(2)
    protocol.probe_render_upload_payload(CrystalLLM::Attachment.new(FIXTURE), expires_in: 7200_i64)["expiry"]
      .should eq(2)
  end

  it "rejects a storage URI" do
    protocol.rejected_options("upload").should eq(%w[uri])
    expect_raises(ArgumentError, /Mistral upload does not accept uri/) do
      protocol.reject_options("upload", uri: "x://a")
    end
  end

  it "uploads a file and keeps the MIME type the provider reports" do
    reply = FakeLLM.json({id: "file_123", filename: "ruby.txt", bytes: 12, created_at: 1_700_000_000,
                          mimetype: "application/octet-stream", purpose: "batch"})
    MistralSpec.with_server(reply) do |provider, requests|
      file = provider.upload_file(FIXTURE, purpose: "batch",
        provider_options: CrystalLLM::Support::JSONValue.object(visibility: "workspace"))

      file.id.should eq("file_123")
      file.provider.should eq("mistral")
      file.filename.should eq("ruby.txt")
      file.byte_size.should eq(12)
      file.mime_type.should eq("application/octet-stream")
      file.purpose.should eq("batch")
      file.created_at.should eq(Time.unix(1_700_000_000))
      file.status.should be_nil
      requests.first.resource.should eq("/v1/files")
      requests.first.body.should contain(%(name="purpose"))
      requests.first.body.should contain(%(name="visibility"))
      requests.first.body.should contain("workspace")
    end
  end

  it "sends an unknown option in the form, before the file" do
    MistralSpec.with_server(FakeLLM.json({id: "file_1", filename: "ruby.txt"})) do |provider, requests|
      provider.upload_file(FIXTURE, provider_options: CrystalLLM::Support::JSONValue.object(anything: 1))

      names = field_names(requests.first.body)
      names.should contain("anything")
      names.last.should eq("file")
    end
  end

  it "never lets an option replace the file part" do
    MistralSpec.with_server(FakeLLM.json({id: "file_1", filename: "ruby.txt"})) do |provider, requests|
      provider.upload_file(FIXTURE, provider_options: CrystalLLM::Support::JSONValue.object(file: "replaced"))

      body = requests.first.body
      field_names(body).count("file").should eq(1)
      body.should_not contain("replaced")
      body.should contain(File.read(FIXTURE))
    end
  end

  it "finds a file, marking a deleted one" do
    MistralSpec.with_server(FakeLLM.json({id: "file_123", deleted: true})) do |provider, requests|
      file = provider.find_file("file_123")

      file.status.should eq("deleted")
      requests.first.resource.should eq("/v1/files/file_123")
    end
  end

  it "downloads file content" do
    reply = FakeLLM::Reply.new(body: "contents", content_type: "application/octet-stream")
    MistralSpec.with_server(reply) do |provider, requests|
      provider.download_file("file_123").should eq("contents")
      requests.first.resource.should eq("/v1/files/file_123/content")
    end
  end
end
