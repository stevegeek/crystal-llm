# ported from spec/ruby_llm/protocols/perplexity/files_spec.rb @ ruby_llm 2.3.0
#
# Where ruby_llm stubs the connection, a local server answers it.
require "../../providers/perplexity_helper"

private DATA = %({"id": "file_123", "filename": "numbers.csv", "bytes": 9, "created_at": 100})

private def data(extra : String? = nil) : JSON::Any
  fields = JSON.parse(DATA).as_h
  fields.merge!(JSON.parse(extra).as_h) if extra
  JSON::Any.new(fields)
end

private def protocol(provider = PerplexitySpec.provider) : CrystalLLM::Protocols::Perplexity::Files
  CrystalLLM::Protocols::Perplexity::Files.new(provider)
end

describe CrystalLLM::Protocols::Perplexity::Files do
  it "is the provider's Files API" do
    PerplexitySpec.provider.files?.should be_true
    CrystalLLM::Providers::Perplexity.protocols["files"].should eq(CrystalLLM::Protocols::Perplexity::Files)
  end

  it "binds a generated file to its response and preserves native metadata" do
    file = protocol.parse_response_file("resp_123", data)

    file.id.should eq("resp_123/files/file_123")
    file.filename.should eq("numbers.csv")
    file.byte_size.should eq(9)
    file.provider.should eq("perplexity")
    file.created_at.should eq(Time.unix(100))
    file.downloadable.should be_true
    file.metadata.should eq(data.as_h.merge({"response_id" => JSON::Any.new("resp_123")}))
  end

  it "finds and downloads only the bound generated file through the provider connection" do
    listing = FakeLLM.json(%({"data": [#{DATA}]}))
    content = FakeLLM::Reply.new(body: "value\n91\n", content_type: "text/csv")
    CompatSpec.with_server(listing, content) do |base, requests|
      files = protocol(PerplexitySpec.provider(base))

      files.find("resp_123/files/file_123").filename.should eq("numbers.csv")
      files.download("resp_123/files/file_123").should eq("value\n91\n")
      requests.map(&.resource).should eq(%w[/v1/agent/resp_123/files /v1/agent/resp_123/files/file_123/content])
    end
  end

  it "rejects arbitrary URLs and traversal without sending credentials" do
    CompatSpec.with_server(FakeLLM.json(%({}))) do |base, requests|
      files = protocol(PerplexitySpec.provider(base))

      ["https://example.com/file", "resp/../../files/file", "resp/files/file?token=123", "a/b"].each do |id|
        expect_raises(ArgumentError, /must be a file id or response_id/) { files.download(id) }
      end
      requests.should be_empty
    end
  end

  it "reports a generated file the response does not list" do
    CompatSpec.with_server(FakeLLM.json(%({"data": []}))) do |base, _|
      expect_raises(CrystalLLM::Error, /was not found/) do
        protocol(PerplexitySpec.provider(base)).find("resp_123/files/file_123")
      end
    end
  end

  it "refuses a generated file whose id would leave its response" do
    expect_raises(ArgumentError, /must be a file id/) do
      protocol.parse_response_file("resp_123", data(%({"id": "../secret"})))
    end
  end

  it "reads the MIME type from either field a generated file reports" do
    protocol.parse_response_file("resp_123", data(%({"mime_type": "text/csv"}))).mime_type.should eq("text/csv")
    protocol.parse_response_file("resp_123", data(%({"content_type": "text/plain"}))).mime_type
      .should eq("text/plain")
  end

  it "reads a generated file's own file_id and size_bytes" do
    file = protocol.parse_response_file("resp_123", data(%({"file_id": "file_9", "bytes": null, "size_bytes": 12})))

    file.id.should eq("resp_123/files/file_9")
    file.byte_size.should eq(12)
  end

  it "uploads batch input with its purpose to the Files API" do
    reply = FakeLLM.json(%({"id": "file_456", "filename": "batch.jsonl", "bytes": 7, "created_at": 100,
                            "expires_at": 200, "purpose": "batch"}))
    CompatSpec.with_server(reply) do |base, requests|
      file = protocol(PerplexitySpec.provider(base)).upload(IO::Memory.new(%({"a":1})), filename: "batch.jsonl",
        purpose: "batch")

      {requests.first.method, requests.first.resource}.should eq({"POST", "/v1/files"})
      requests.first.headers["Content-Type"].should start_with("multipart/form-data")
      requests.first.body.should contain(%(name="purpose"\r\n\r\nbatch))
      requests.first.body.should contain(%(name="file"; filename="batch.jsonl"))
      file.id.should eq("file_456")
      file.purpose.should eq("batch")
      file.expires_at.should eq(Time.unix(200))
      file.mime_type.should eq("application/jsonl")
    end
  end

  it "finds and downloads a stored batch file by its own id" do
    CompatSpec.with_server(FakeLLM.json(DATA), FakeLLM::Reply.new(body: "{}\n", content_type: "application/jsonl")) do |base, requests|
      files = protocol(PerplexitySpec.provider(base))

      files.find("file_456").id.should eq("file_123")
      files.download("file_456").should eq("{}\n")
      requests.map(&.resource).should eq(%w[/v1/files/file_456 /v1/files/file_456/content])
    end
  end
end
