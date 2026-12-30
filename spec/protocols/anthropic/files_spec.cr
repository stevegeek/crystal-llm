# ported from the Anthropic examples of spec/ruby_llm/protocols/files_spec.rb,
# files_provider_options_spec.rb, and rejected_options_spec.rb @ ruby_llm 2.3.0
#
# Where ruby_llm stubs HTTP, the requests here go to a server on 127.0.0.1.
require "../anthropic_helper"

private record Part, name : String, body : String, filename : String?, content_type : String?

# The parts of a multipart request, in the order they were sent.
private def form_parts(request : TransportSpec::Request) : Array(Part)
  boundary = request.headers["Content-Type"].split("boundary=", 2).last
  parts = [] of Part
  HTTP::FormData.parse(IO::Memory.new(request.body), boundary) do |part|
    parts << Part.new(part.name, part.body.gets_to_end, part.filename, part.headers["Content-Type"]?)
  end
  parts
end

private TEXT = AnthropicSpec.fixture("ruby.txt")
private FILE = %({"id": "file_123", "filename": "document.pdf", "mime_type": "application/pdf", "size_bytes": 1024,
  "created_at": "2025-01-01T00:00:00Z", "expires_at": "2026-11-02T10:00:00Z", "downloadable": false})

describe CrystalLLM::Protocols::Anthropic::Files do
  it "is the files protocol of the Anthropic provider" do
    CrystalLLM::Providers::Anthropic.protocols["files"].should eq(CrystalLLM::Protocols::Anthropic::Files)
    AnthropicSpec.provider.files?.should be_true
  end

  it "uploads to the beta Files API" do
    AnthropicSpec.with_server(FakeLLM.json(%({"id": "file_1", "filename": "ruby.txt"}))) do |provider, requests|
      file = provider.upload_file(TEXT)

      requests.first.method.should eq("POST")
      requests.first.resource.should eq("/v1/files")
      requests.first.headers["anthropic-beta"].should eq("files-api-2025-04-14")
      requests.first.headers["x-api-key"].should eq("test-key")
      parts = form_parts(requests.first)
      parts.map(&.name).should eq(%w[file])
      parts.first.filename.should eq("ruby.txt")
      parts.first.content_type.should eq("text/plain")
      parts.first.body.should eq(File.read(TEXT))
      file.id.should eq("file_1")
      file.provider.should eq("anthropic")
    end
  end

  it "turns expires_in into expires_in_seconds and reads the expiry back" do
    AnthropicSpec.with_server(FakeLLM.json(%({"id": "file_1", "filename": "ruby.txt",
      "expires_at": "2026-11-02T10:00:00Z"}))) do |provider, requests|
      file = provider.upload_file(TEXT, expires_in: 3600)

      parts = form_parts(requests.first)
      parts.map(&.name).should eq(%w[expires_in_seconds file])
      parts.first.body.should eq("3600")
      file.expires_at.should eq(Time.utc(2026, 11, 2, 10))
    end
  end

  it "names the multipart file part with the given content type" do
    AnthropicSpec.with_server(FakeLLM.json(%({"id": "file_1", "filename": "ruby.txt"}))) do |provider, requests|
      provider.upload_file(TEXT, content_type: "application/x-custom")

      form_parts(requests.first).last.content_type.should eq("application/x-custom")
    end
  end

  it "refuses the upload options the API has no field for" do
    provider = AnthropicSpec.provider

    expect_raises(ArgumentError, "Anthropic upload does not accept purpose") do
      provider.upload_file(TEXT, purpose: "a")
    end
    expect_raises(ArgumentError, "Anthropic upload does not accept uri") do
      provider.upload_file(TEXT, uri: "x://a")
    end
    CrystalLLM::Protocols::Anthropic::Files.new(provider).rejected_options("paint").should be_empty
  end

  it "adds the beta header to file requests, and normalizes ISO timestamps" do
    AnthropicSpec.with_server(FakeLLM.json(FILE)) do |provider, requests|
      file = provider.find_file("file_123")

      requests.first.method.should eq("GET")
      requests.first.resource.should eq("/v1/files/file_123")
      requests.first.headers["anthropic-beta"].should eq("files-api-2025-04-14")
      file.id.should eq("file_123")
      file.filename.should eq("document.pdf")
      file.mime_type.should eq("application/pdf")
      file.byte_size.should eq(1024)
      file.created_at.should eq(Time.utc(2025, 1, 1))
      file.expires_at.should eq(Time.utc(2026, 11, 2, 10))
      file.downloadable.should be_false
      file.metadata["size_bytes"].should eq(1024)
    end
  end

  it "downloads the bytes of a file" do
    reply = FakeLLM::Reply.new(body: "%PDF-1.7", content_type: "application/pdf")
    AnthropicSpec.with_server(reply) do |provider, requests|
      provider.download_file("file_123").should eq("%PDF-1.7")

      requests.first.resource.should eq("/v1/files/file_123/content")
      requests.first.headers["anthropic-beta"].should eq("files-api-2025-04-14")
    end
  end
end
