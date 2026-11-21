# ported from the OpenRouter examples of spec/ruby_llm/protocols/files_spec.rb and
# spec/ruby_llm/protocols/files_provider_options_spec.rb @ ruby_llm 2.2.3.

require "../../spec_helper"
require "../../support/openrouter_provider"

private FILE = %({"id": "file-1", "filename": "report.pdf", "size_bytes": 9, "created_at": 1700000000,
  "mime_type": "application/pdf", "downloadable": false})

# The names of the fields of a multipart body, in order.
private def field_names(body : String) : Array(String)
  body.scan(/(?<!file)name="([^"]+)"/).map(&.[1])
end

describe CrystalLLM::Protocols::OpenRouter::Files do
  it "is the provider's files protocol" do
    CrystalLLM::Providers::OpenRouter.protocols["files"].should eq(CrystalLLM::Protocols::OpenRouter::Files)
    OpenRouterSpec.provider.files?.should be_true
  end

  it "reads the description of an uploaded file" do
    OpenRouterSpec.with_server(FakeLLM.json(FILE)) do |provider, requests|
      file = provider.upload_file(IO::Memory.new("pdf bytes"), filename: "report.pdf")

      file.id.should eq("file-1")
      file.provider.should eq("openrouter")
      file.filename.should eq("report.pdf")
      file.byte_size.should eq(9)
      file.created_at.should eq(Time.unix(1_700_000_000))
      file.mime_type.should eq("application/pdf")
      file.downloadable.should be_false
      requests.first.resource.should eq("/api/v1/files")
    end
  end

  it "finds a file by its id" do
    OpenRouterSpec.with_server(FakeLLM.json(%({"id": "file-1"}))) do |provider, requests|
      file = provider.find_file("file-1")

      file.id.should eq("file-1")
      file.filename.should be_nil
      requests.first.resource.should eq("/api/v1/files/file-1")
    end
  end

  it "normalizes file metadata" do
    reply = FakeLLM.json(%({"id": "file_123", "filename": "document.pdf", "mime_type": "application/pdf",
      "size_bytes": 1024, "created_at": "2025-01-01T00:00:00Z", "downloadable": false}))

    OpenRouterSpec.with_server(reply) do |provider, _requests|
      file = provider.find_file("file_123")

      file.id.should eq("file_123")
      file.provider.should eq("openrouter")
      file.filename.should eq("document.pdf")
      file.byte_size.should eq(1024)
      file.mime_type.should eq("application/pdf")
      file.created_at.should eq(Time.utc(2025, 1, 1))
      file.downloadable.should be_false
    end
  end

  it "sends an unknown option in the form, before the file" do
    OpenRouterSpec.with_server(FakeLLM.json(%({"id": "file_1", "filename": "ruby.txt"}))) do |provider, requests|
      provider.upload_file(Path[OpenRouterSpec::FIXTURES, "ruby.txt"],
        provider_options: OpenRouterSpec.json(%({"anything": 1})))

      names = field_names(requests.first.body)
      names.should contain("anything")
      names.last.should eq("file")
    end
  end

  it "never lets an option replace the file part" do
    OpenRouterSpec.with_server(FakeLLM.json(%({"id": "file_1", "filename": "ruby.txt"}))) do |provider, requests|
      provider.upload_file(Path[OpenRouterSpec::FIXTURES, "ruby.txt"],
        provider_options: OpenRouterSpec.json(%({"file": "replaced"})))

      body = requests.first.body
      field_names(body).count("file").should eq(1)
      body.should_not contain("replaced")
      body.should contain(File.read(File.join(OpenRouterSpec::FIXTURES, "ruby.txt")))
    end
  end
end
