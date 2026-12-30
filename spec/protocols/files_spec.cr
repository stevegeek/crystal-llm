# ported from spec/ruby_llm/protocols/files_spec.rb and
# spec/ruby_llm/protocols/files_provider_options_spec.rb @ ruby_llm 2.3.0
#
# The upstream examples of other providers' Files APIs move here with their
# protocols. The private seams ruby_llm calls with `send` are exercised
# through `upload`, `find`, and `download` against a local server.
require "http/formdata"
require "../spec_helper"
require "../support/transport_helpers"

class CrystalLLM::Configuration
  nilable_string_option files_spec_api_base
end

# A provider whose Files API is OpenAI's.
class FilesSpecProvider < CrystalLLM::Provider
  protocol :files, CrystalLLM::Protocols::OpenAI::Files

  def api_base : String
    @config.files_spec_api_base || "http://127.0.0.1:9/v1"
  end

  def headers : Hash(String, String)
    {"Authorization" => "Bearer test"}
  end
end

# A Files API that only says where its files are.
class FilesSpecBareProtocol < CrystalLLM::Protocols::Files
end

# Reads an attachment through the seams storage protocols upload with.
class FilesSpecSources < CrystalLLM::Protocols::Files
  def read(attachment : CrystalLLM::Attachment) : {String, Int64}
    {with_file_body(attachment, &.gets_to_end), file_size(attachment)}
  end
end

class FilesSpecBareProvider < CrystalLLM::Provider
  protocol :files, FilesSpecBareProtocol

  def api_base : String
    @config.files_spec_api_base || "http://127.0.0.1:9/v1"
  end

  def headers : Hash(String, String)
    {} of String => String
  end
end

private FIXTURE_PATH = File.expand_path("../fixtures/ruby.txt", __DIR__)

private record FilesSpecPart, name : String, body : String, filename : String?, content_type : String?

# The parts of a multipart request, in the order they were sent.
private def form_parts(request : TransportSpec::Request) : Array(FilesSpecPart)
  boundary = request.headers["Content-Type"].split("boundary=", 2).last
  parts = [] of FilesSpecPart
  HTTP::FormData.parse(IO::Memory.new(request.body), boundary) do |part|
    parts << FilesSpecPart.new(part.name, part.body.gets_to_end, part.filename, part.headers["Content-Type"]?)
  end
  parts
end

private def with_files_server(body : String, klass = FilesSpecProvider, content_type : String = "application/json", &)
  handler = ->(context : HTTP::Server::Context, _count : Int32) do
    context.response.content_type = content_type
    context.response.print(body)
  end
  TransportSpec.with_server(handler) do |base, requests|
    config = CrystalLLM.config.dup
    config.files_spec_api_base = "#{base}/v1"
    config.max_retries = 0
    yield klass.new(config), requests
  end
end

# A configuration that logs to *io*.
private def logging_config(config : CrystalLLM::Configuration, io : IO) : CrystalLLM::Configuration
  config = config.dup
  config.logger = Log.new("spec", Log::IOBackend.new(io, dispatcher: Log::DispatchMode::Sync), Log::Severity::Debug)
  config
end

# How many downloads of a remote file *log* shows.
private def downloads(log : IO::Memory) : Int32
  log.to_s.scan(/GET \S+\/ruby\.txt/).size
end

# A provider, what its configuration logs, and the URL of a file: the log a
# download shows up in says whose configuration it was made with.
private def with_remote_file(& : FilesSpecProvider, IO::Memory, String ->) : Nil
  handler = ->(context : HTTP::Server::Context, _count : Int32) do
    if context.request.path == "/ruby.txt"
      context.response.content_type = "text/plain"
      context.response.print("ruby")
    else
      TransportSpec.json(context, 200, %({"id": "file_123"}))
    end
  end
  TransportSpec.with_server(handler) do |base, _requests|
    log = IO::Memory.new
    config = logging_config(CrystalLLM.config, log)
    config.files_spec_api_base = "#{base}/v1"
    yield FilesSpecProvider.new(config), log, "#{base}/ruby.txt"
  end
end

private FILE_BODY = %({"id": "file-abc123", "object": "file", "purpose": "user_data"})

describe CrystalLLM::Protocols::Files do
  describe CrystalLLM::Protocols::OpenAI::Files do
    it "builds an upload payload from a path" do
      with_files_server(FILE_BODY) do |provider, requests|
        provider.upload_file(FIXTURE_PATH, purpose: "batch")

        requests.first.method.should eq("POST")
        requests.first.resource.should eq("/v1/files")
        requests.first.headers["Content-Type"].should start_with("multipart/form-data; boundary=")
        parts = form_parts(requests.first)
        parts.map(&.name).should eq(%w[purpose file])
        parts.first.body.should eq("batch")
        parts.last.filename.should eq("ruby.txt")
        parts.last.content_type.should eq("text/plain")
        parts.last.body.should eq(File.read(FIXTURE_PATH))
      end
    end

    it "sends the fields before the file part" do
      with_files_server(FILE_BODY) do |provider, requests|
        file = provider.upload_file(FIXTURE_PATH, purpose: "user_data")

        body = requests.first.body
        body.index!(%(name="purpose")).should be < body.index!(%(name="file"))
        file.id.should eq("file-abc123")
        file.purpose.should eq("user_data")
        file.provider.should eq("filesspecprovider")
        file.mime_type.should eq("text/plain")
      end
    end

    it "translates expires_in to the anchored expires_after shape" do
      with_files_server(FILE_BODY) do |provider, requests|
        provider.upload_file(FIXTURE_PATH, purpose: "batch", expires_in: 3600)

        parts = form_parts(requests.first)
        parts.map(&.name).should eq(["purpose", "expires_after[anchor]", "expires_after[seconds]", "file"])
        parts[1].body.should eq("created_at")
        parts[2].body.should eq("3600")
      end
    end

    it "leaves the purpose requirement to OpenAI" do
      with_files_server(FILE_BODY) do |provider, requests|
        provider.upload_file(FIXTURE_PATH)

        form_parts(requests.first).map(&.name).should eq(%w[file])
      end
    end

    it "rejects a uri, which the API has no field for" do
      with_files_server(FILE_BODY) do |provider, requests|
        expect_raises(ArgumentError, /does not accept uri/) do
          provider.upload_file(FIXTURE_PATH, uri: "gs://bucket/file")
        end
        requests.should be_empty
      end
    end

    it "uploads an IO under the given name and content type" do
      with_files_server(FILE_BODY) do |provider, requests|
        provider.upload_file(IO::Memory.new(%({"a":1}\n)), filename: "batch.jsonl", purpose: "batch")
        provider.upload_file(IO::Memory.new("plain"), filename: "notes.txt", content_type: "application/x-notes")

        first = form_parts(requests[0]).last
        first.filename.should eq("batch.jsonl")
        first.content_type.should eq("application/jsonl")
        first.body.should eq(%({"a":1}\n))
        second = form_parts(requests[1]).last
        second.filename.should eq("notes.txt")
        second.content_type.should eq("application/x-notes")
      end
    end

    it "uploads an Attachment as it is, or under a new name" do
      with_files_server(FILE_BODY) do |provider, requests|
        attachment = CrystalLLM::Attachment.new(FIXTURE_PATH)
        provider.upload_file(attachment)
        provider.upload_file(attachment, filename: "renamed.txt")

        form_parts(requests[0]).last.filename.should eq("ruby.txt")
        form_parts(requests[1]).last.filename.should eq("renamed.txt")
        form_parts(requests[1]).last.body.should eq(File.read(FIXTURE_PATH))
      end
    end

    it "keeps the declared MIME type when renaming an attachment" do
      with_files_server(%({"id": "file_123"})) do |provider, requests|
        attachment = CrystalLLM::Attachment.new(IO::Memory.new("a,b\n1,2\n"), filename: "events.txt",
          mime_type: "text/csv")

        upload = provider.upload_file(attachment, filename: "renamed.txt", purpose: "user_data")

        part = form_parts(requests.first).last
        part.filename.should eq("renamed.txt")
        part.content_type.should eq("text/csv")
        part.body.should eq("a,b\n1,2\n")
        upload.mime_type.should eq("text/csv")
        attachment.filename.should eq("events.txt")
      end
    end

    it "infers the type from the new filename when the attachment has no declared MIME type" do
      with_files_server(%({"id": "file_123"})) do |provider, _requests|
        attachment = CrystalLLM::Attachment.new(IO::Memory.new("a,b\n1,2\n"), filename: "events.txt")

        provider.upload_file(attachment, filename: "events.csv").mime_type.should eq("text/csv")
      end
    end

    describe "with an attachment of a remote file" do
      it "downloads it with the configuration of the upload" do
        with_remote_file do |provider, log, url|
          provider.upload_file(CrystalLLM::Attachment.new(url, mime_type: "text/plain"))
          provider.upload_file(CrystalLLM::Attachment.new(url, mime_type: "text/plain"), filename: "renamed.txt")

          downloads(log).should eq(2)
        end
      end

      it "leaves a reusable attachment without an upload-specific default" do
        with_remote_file do |provider, log, url|
          attachment = CrystalLLM::Attachment.new(url, filename: "original.txt", mime_type: "text/plain")
          provider.upload_file(attachment, filename: "renamed.txt")
          provider.upload_file(attachment)

          attachment.config.should be(CrystalLLM.config)
          downloads(log).should eq(2)
        end
      end

      it "downloads it with the configuration it was built with" do
        with_remote_file do |provider, log, url|
          own_log = IO::Memory.new
          config = logging_config(CrystalLLM.config, own_log)
          provider.upload_file(CrystalLLM::Attachment.new(url, config: config, mime_type: "text/plain"))
          provider.upload_file(CrystalLLM::Attachment.new(url, config: config, mime_type: "text/plain"),
            filename: "renamed.txt")

          downloads(own_log).should eq(2)
          downloads(log).should eq(0)
        end
      end
    end

    it "normalizes file metadata" do
      body = %({"id": "file_123", "filename": "batch.jsonl", "bytes": 123, "created_at": 1700000000,
                "expires_at": 1700086400, "status": "processed", "purpose": "batch"})
      with_files_server(body) do |provider, requests|
        file = provider.find_file("file_123")

        requests.first.method.should eq("GET")
        requests.first.resource.should eq("/v1/files/file_123")
        file.id.should eq("file_123")
        file.provider.should eq("filesspecprovider")
        file.filename.should eq("batch.jsonl")
        file.byte_size.should eq(123)
        file.created_at.should eq(Time.unix(1_700_000_000))
        file.expires_at.should eq(Time.unix(1_700_086_400))
        file.status.should eq("processed")
        file.purpose.should eq("batch")
        file.mime_type.should be_nil
        file.metadata["bytes"].should eq(123)
      end
    end

    it "reads timestamps given as digits or as ISO 8601 text" do
      body = %({"id": "file_123", "created_at": "1700000000", "expires_at": "2025-01-01T00:00:00Z"})
      with_files_server(body) do |provider, _requests|
        file = provider.find_file("file_123")

        file.created_at.should eq(Time.unix(1_700_000_000))
        file.expires_at.should eq(Time.utc(2025, 1, 1))
      end
      with_files_server(%({"id": "file_123", "created_at": 0})) do |provider, _requests|
        file = provider.find_file("file_123")

        file.created_at.should eq(Time.unix(0))
        file.expires_at.should be_nil
      end
    end

    it "raises the provider error when a download fails" do
      handler = ->(context : HTTP::Server::Context, _count : Int32) do
        TransportSpec.json(context, 404, %({"error":{"message":"No such File object: file_123"}}))
      end
      TransportSpec.with_server(handler) do |base, _requests|
        config = CrystalLLM.config.dup
        config.files_spec_api_base = "#{base}/v1"
        config.max_retries = 0
        expect_raises(CrystalLLM::Error, "No such File object: file_123") do
          FilesSpecProvider.new(config).download_file("file_123")
        end
      end
    end

    it "sizes a file and rewinds an IO it read, from disk or from content" do
      with_files_server(FILE_BODY) do |provider, requests|
        io = IO::Memory.new("bytes")
        io.gets_to_end
        provider.upload_file(io, filename: "a.txt")
        form_parts(requests.last).last.body.should eq("bytes")

        files = FilesSpecSources.new(provider)
        files.read(CrystalLLM::Attachment.new(FIXTURE_PATH)).should eq({File.read(FIXTURE_PATH), File.size(FIXTURE_PATH)})
        io.gets_to_end
        files.read(CrystalLLM::Attachment.new(io, filename: "a.txt")).should eq({"bytes", 5})
      end
      with_remote_file do |provider, _log, url|
        FilesSpecSources.new(provider).read(CrystalLLM::Attachment.new(url, mime_type: "text/plain")).should eq({"ruby", 4})
      end
    end

    it "downloads the bytes of a file without parsing them" do
      body = %({"content":"Hello"}\n)
      with_files_server(body) do |provider, requests|
        provider.download_file("file_123").should eq(body)

        requests.first.resource.should eq("/v1/files/file_123/content")
        requests.first.headers["Accept"].should eq("application/octet-stream")
      end
    end

    it "rejects no options outside uploads and listing" do
      with_files_server(FILE_BODY) do |provider, _requests|
        files = CrystalLLM::Protocols::Files.new(provider)
        files.rejected_options("download").should be_empty
        files.rejected_options("list").should eq(%w[uri])
      end
    end

    it "does not list the files under a URI" do
      with_files_server(FILE_BODY) do |provider, _requests|
        expect_raises(CrystalLLM::Error, "filesspecprovider doesn't support file listing") do
          provider.protocols["files"].new(provider).list_uris("gs://bucket")
        end
      end
    end
  end

  describe "upload provider_options" do
    it "sends an unknown option in the form, before the file" do
      with_files_server(FILE_BODY) do |provider, requests|
        provider.upload_file(FIXTURE_PATH, provider_options: json_hash(%({"anything": 1})))

        parts = form_parts(requests.first)
        parts.map(&.name).should eq(%w[anything file])
        parts.first.body.should eq("1")
      end
    end

    it "never lets an option replace the file part" do
      with_files_server(FILE_BODY) do |provider, requests|
        provider.upload_file(FIXTURE_PATH, provider_options: json_hash(%({"file": "replaced"})))

        parts = form_parts(requests.first)
        parts.count { |part| part.name == "file" }.should eq(1)
        requests.first.body.should_not contain("replaced")
        parts.last.body.should eq(File.read(FIXTURE_PATH))
      end
    end

    it "lets an option replace a field of the protocol" do
      with_files_server(FILE_BODY) do |provider, requests|
        provider.upload_file(FIXTURE_PATH, purpose: "batch", provider_options: json_hash(%({"purpose": "vision"})))

        parts = form_parts(requests.first)
        parts.map(&.name).should eq(%w[purpose file])
        parts.first.body.should eq("vision")
      end
    end
  end

  describe "a protocol that defines no seam" do
    it "rejects the options it has no field for" do
      with_files_server(FILE_BODY, FilesSpecBareProvider) do |provider, _requests|
        expect_raises(ArgumentError, /does not accept purpose, expires_in/) do
          provider.upload_file(FIXTURE_PATH, purpose: "batch", expires_in: 60)
        end
      end
    end

    it "uploads the file alone, and cannot read the answer" do
      with_files_server(FILE_BODY, FilesSpecBareProvider) do |provider, requests|
        expect_raises(NotImplementedError, /parse_file_response/) { provider.upload_file(FIXTURE_PATH) }

        form_parts(requests.first).map(&.name).should eq(%w[file])
      end
    end
  end
end
