# ported from spec/ruby_llm/protocols/zai/files_spec.rb @ ruby_llm 2.3.0
#
# The examples that need the Z.ai API itself (`:live`) are covered by the
# upload and inline PDF examples here and in spec/providers/zai_spec.cr.
require "../../spec_helper"
require "../../support/compatible_providers"

private PDF = Path[CompatSpec::FIXTURES, "sample.pdf"]

# Z.ai's Files protocol with its private hooks callable.
private class ZAIFilesProbe < CrystalLLM::Protocols::ZAI::Files
  def upload_payload(attachment : CrystalLLM::Attachment, purpose : String? = nil) : CrystalLLM::Transport::Multipart::Form
    render_upload_payload(attachment, purpose: purpose)
  end

  def file_response(data : JSON::Any) : CrystalLLM::UploadedFile
    parse_file_response(data)
  end
end

private def provider(base : String? = nil) : CrystalLLM::Providers::ZAI
  CrystalLLM::Providers::ZAI.new(CompatSpec.config do |config|
    config.zai_api_key = "test"
    config.zai_api_base = base
  end)
end

private def protocol : ZAIFilesProbe
  ZAIFilesProbe.new(provider)
end

describe CrystalLLM::Protocols::ZAI::Files do
  it "uploads for chat by default and leaves other purposes to Z.ai" do
    pdf = CrystalLLM::Attachment.new(PDF)

    protocol.upload_payload(pdf)["purpose"].should eq("user_data")
    protocol.upload_payload(pdf, "agent")["purpose"].should eq("agent")
    provider.files?.should be_true
  end

  it "uploads to the files endpoint and keeps what Z.ai reports" do
    reply = FakeLLM.json({id: "file-9", object: "file", filename: "sample.pdf", purpose: "user_data",
                          bytes: File.size(PDF), created_at: 1_794_255_653_907})
    CompatSpec.with_server(reply) do |base, requests|
      file = provider(base).upload_file(PDF)

      requests.first.resource.should eq("/files")
      requests.first.body.scrub.should contain(%(name="purpose"\r\n\r\nuser_data))
      file.id.should eq("file-9")
      file.filename.should eq("sample.pdf")
      file.purpose.should eq("user_data")
      file.byte_size.should eq(File.size(PDF))
      file.provider.should eq("zai")
    end
  end

  it "rejects the options Z.ai has no field for" do
    expect_raises(ArgumentError, /expires_in/) { provider.upload_file(PDF, expires_in: 3600) }
    expect_raises(ArgumentError, /uri/) { provider.upload_file(PDF, uri: "somewhere") }
  end

  it "reads creation times in milliseconds" do
    file = protocol.file_response(JSON.parse(%({"id": "a.pdf", "created_at": 1794255653907})))

    file.created_at.should eq(Time.unix_ms(1_794_255_653_907))
    file.downloadable.should be_false
  end

  it "reports that uploaded files cannot be read back" do
    expect_raises(CrystalLLM::Error, /does not support retrieving/) { protocol.find("a.pdf") }
    expect_raises(CrystalLLM::Error, /does not support downloading/) { protocol.download("a.pdf") }
    expect_raises(CrystalLLM::Error, /does not support downloading/) { provider.download_file("a.pdf") }
  end
end
