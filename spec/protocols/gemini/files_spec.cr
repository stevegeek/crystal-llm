# ported from the Gemini examples of spec/ruby_llm/protocols/files_spec.rb and
# spec/ruby_llm/protocols/files_provider_options_spec.rb @ ruby_llm 2.2.3.
#
# The requests ruby_llm stubs go to a local server, and the private seams it
# calls with `send` are read through a subclass. The examples about waiting
# for a file, `find`, and failed requests are additions.

require "../../spec_helper"
require "../../support/gemini_provider"

# Reads the private seams ruby_llm's examples call with `send`.
private class ExposedFiles < CrystalLLM::Protocols::Gemini::Files
  def exposed_upload_url : String
    gemini_upload_url
  end

  def exposed_file_info_url(file_id : String) : String
    file_info_url(file_id)
  end

  def exposed_parse_file_response(data : String) : CrystalLLM::UploadedFile
    parse_file_response(JSON.parse(data))
  end

  def exposed_waits : {Time::Span, Time::Span}
    {processing_poll_interval, processing_timeout}
  end
end

# Waits for a file without sleeping, for at most *wait*.
private class NoWaitFiles < CrystalLLM::Protocols::Gemini::Files
  property wait : Time::Span = 1.minute

  private def processing_poll_interval : Time::Span
    Time::Span.zero
  end

  private def processing_timeout : Time::Span
    @wait
  end
end

private FIXTURE_PATH = File.expand_path("../../fixtures/ruby.txt", __DIR__)

private ACTIVE_FILE = %({"file":{"name":"files/abc","displayName":"ruby.txt","state":"ACTIVE"}})

private alias Handler = Proc(HTTP::Server::Context, Int32, Nil)

private def gemini_provider(api_base : String? = nil) : CrystalLLM::Providers::Gemini
  GeminiSpec.provider(GeminiSpec.config(api_base))
end

# Runs a server that answers with *handler*, and yields a Gemini provider
# whose API base is its `/v1beta`, a files protocol of it that does not
# sleep, and the requests.
private def with_gemini(handler : Handler,
                        & : CrystalLLM::Provider, NoWaitFiles, Array(TransportSpec::Request) ->) : Nil
  TransportSpec.with_server(handler) do |base, requests|
    provider = gemini_provider("#{base}/v1beta")
    yield provider.as(CrystalLLM::Provider), NoWaitFiles.new(provider), requests
  end
end

# Answers the two requests of an upload: the start with an upload URL on the
# same server, the bytes with *stored*. Later requests get the *polls*, one
# after the other.
private def upload_handler(stored : String = ACTIVE_FILE, polls : Array(String) = [] of String,
                           upload_url_header : String? = "X-Goog-Upload-URL") : Handler
  polled = 0
  Handler.new do |context, _count|
    request = context.request
    if request.method == "POST" && request.path == "/upload/v1beta/files"
      if upload_url_header
        context.response.headers[upload_url_header] = "http://#{request.headers["Host"]}/session?upload_id=1"
      end
    elsif request.method == "POST" && request.path == "/session"
      TransportSpec.json(context, 200, stored)
    else
      TransportSpec.json(context, 200, polls[{polled, polls.size - 1}.min])
      polled += 1
    end
    nil
  end
end

# Answers `files/abc` with a file whose download URI is *path* on the same
# server, and the download with *download*.
private def download_handler(path : String, &download : HTTP::Server::Context ->) : Handler
  Handler.new do |context, _count|
    request = context.request
    if request.path == "/v1beta/files/abc"
      uri = "http://#{request.headers["Host"]}#{path}"
      TransportSpec.json(context, 200, %({"name":"files/abc","downloadUri":"#{uri}"}))
    else
      download.call(context)
    end
    nil
  end
end

private def file_json(state : String) : String
  %({"name":"files/abc","displayName":"clip.mp4","state":"#{state}"})
end

describe CrystalLLM::Protocols::Gemini::Files do
  it "sends the request headers with an upload and lets the API key win" do
    with_gemini(upload_handler) do |provider, files, requests|
      key = provider.headers["x-goog-api-key"]
      provider.config.request_headers = {"X-Gateway-Key" => "gw-secret", "X-Goog-Api-Key" => "gateway"}

      files.upload(FIXTURE_PATH)

      requests.map(&.headers.get("X-Gateway-Key")).should eq([["gw-secret"], ["gw-secret"]])
      requests.map(&.headers.get("X-Goog-Api-Key")).should eq([[key], [key]])
    end
  end

  # Addition: the files protocol the provider registers.
  it "is the provider's files protocol" do
    CrystalLLM::Providers::Gemini.protocols["files"].should eq(CrystalLLM::Protocols::Gemini::Files)
  end

  it "normalizes file metadata" do
    file = ExposedFiles.new(gemini_provider).exposed_parse_file_response(<<-JSON)
      {
        "name": "files/abc",
        "displayName": "video.mp4",
        "sizeBytes": "2048",
        "mimeType": "video/mp4",
        "state": "ACTIVE",
        "createTime": "2025-01-01T00:00:00Z",
        "expirationTime": "2025-01-03T00:00:00Z",
        "uri": "https://generativelanguage.googleapis.com/v1beta/files/abc"
      }
      JSON

    file.id.should eq("files/abc")
    file.filename.should eq("video.mp4")
    file.byte_size.should eq(2048)
    file.mime_type.should eq("video/mp4")
    file.status.should eq("ACTIVE")
    file.uri.should eq("https://generativelanguage.googleapis.com/v1beta/files/abc")
    # Addition: the rest of what is read.
    file.created_at.should eq(Time.utc(2025, 1, 1))
    file.expires_at.should eq(Time.utc(2025, 1, 3))
    file.provider.should eq("gemini")
    file.metadata["sizeBytes"].should eq("2048")
  end

  # Addition: what a resource leaves out, and sizes as Ruby's `to_i` reads them.
  it "reads a file that names only itself" do
    protocol = ExposedFiles.new(gemini_provider)
    file = protocol.exposed_parse_file_response(%({"name": "files/abc", "sizeBytes": 12}))

    file.id.should eq("files/abc")
    file.byte_size.should eq(12)
    file.filename.should be_nil
    file.mime_type.should be_nil
    file.status.should be_nil
    file.uri.should be_nil
    file.created_at.should be_nil
    file.expires_at.should be_nil
    {"12 bytes" => 12, "big" => 0, "1_024" => 1024}.each do |size, expected|
      protocol.exposed_parse_file_response({name: "files/abc", sizeBytes: size}.to_json).byte_size.should eq(expected)
    end
    protocol.exposed_parse_file_response(%({"name": "files/abc", "sizeBytes": 3.0})).byte_size.should eq(3)
  end

  it "prefixes a bare file id with the collection name" do
    protocol = ExposedFiles.new(gemini_provider)

    protocol.exposed_file_info_url("abc").should eq("files/abc")
    protocol.exposed_file_info_url("files/abc").should eq("files/abc")
  end

  it "points uploads at the resumable upload host" do
    ExposedFiles.new(gemini_provider).exposed_upload_url
      .should eq("https://generativelanguage.googleapis.com/upload/v1beta/files")
  end

  # Addition: the other API bases.
  it "derives the upload URL from a configured API base" do
    {
      "https://generativelanguage.googleapis.com/v1"       => "https://generativelanguage.googleapis.com/upload/v1/files",
      "https://generativelanguage.googleapis.com/v1beta//" => "https://generativelanguage.googleapis.com/upload/v1beta/files",
      "https://proxy.example/gemini"                       => "https://proxy.example/gemini/files",
    }.each do |api_base, upload_url|
      ExposedFiles.new(gemini_provider(api_base)).exposed_upload_url.should eq(upload_url)
    end
  end

  # Addition: PROCESSING_POLL_INTERVAL and PROCESSING_TIMEOUT.
  it "waits two seconds between looks at a file, for ten minutes" do
    ExposedFiles.new(gemini_provider).exposed_waits.should eq({2.seconds, 600.seconds})
  end

  # Addition: `Protocols::Files#rejected_options`, which Gemini inherits.
  it "rejects the options the API has no field for" do
    with_gemini(upload_handler) do |provider, _protocol, requests|
      expect_raises(ArgumentError, /does not accept purpose, expires_in, uri/) do
        provider.upload_file(FIXTURE_PATH, purpose: "batch", expires_in: 60, uri: "gs://bucket/file")
      end
      requests.should be_empty
    end
  end

  describe "#upload" do
    it "uploads in two steps and returns the stored file" do
      with_gemini(upload_handler) do |provider, _protocol, requests|
        file = provider.upload_file(FIXTURE_PATH)

        file.id.should eq("files/abc")
        file.filename.should eq("ruby.txt")
        file.status.should eq("ACTIVE")
        requests.map { |request| {request.method, request.resource} }
          .should eq([{"POST", "/upload/v1beta/files"}, {"POST", "/session?upload_id=1"}])

        start = requests.first
        start.body.should eq(%({"file":{"display_name":"ruby.txt"}}))
        start.headers["X-Goog-Upload-Command"].should eq("start")
        start.headers["X-Goog-Api-Key"].should eq("test-key")

        finalize = requests.last
        finalize.body.should eq(File.read(FIXTURE_PATH))
        finalize.headers["X-Goog-Upload-Command"].should eq("upload, finalize")
      end
    end

    # Addition: the other headers of the two requests.
    it "describes the file in the start request and sends its bytes once" do
      with_gemini(upload_handler) do |provider, _protocol, requests|
        provider.upload_file(FIXTURE_PATH)

        start = requests.first
        start.headers["X-Goog-Upload-Protocol"].should eq("resumable")
        start.headers["X-Goog-Upload-Header-Content-Length"].should eq(File.size(FIXTURE_PATH).to_s)
        start.headers["X-Goog-Upload-Header-Content-Type"].should eq("text/plain")
        start.headers["Content-Type"].should eq("application/json")

        finalize = requests.last
        finalize.headers["X-Goog-Api-Key"].should eq("test-key")
        finalize.headers["X-Goog-Upload-Offset"].should eq("0")
        finalize.headers.get?("Content-Length").should eq([File.size(FIXTURE_PATH).to_s])
      end
    end

    # Addition.
    it "sends bytes that are not text unchanged" do
      bytes = Bytes[0xff, 0xd8, 0x00, 0xfe, 0x80, 0x0a]
      with_gemini(upload_handler) do |provider, _protocol, requests|
        provider.upload_file(IO::Memory.new(bytes), filename: "clip.bin")

        requests.last.body.to_slice.should eq(bytes)
        requests.first.headers["X-Goog-Upload-Header-Content-Length"].should eq("6")
        JSON.parse(requests.first.body).dig("file", "display_name").should eq("clip.bin")
      end
    end

    # From files_provider_options_spec.rb. Options are String-keyed here, so
    # "whatever their key type" is one case.
    it "sends options on the File resource, whatever their key type" do
      with_gemini(upload_handler(%({"file":{"name":"files/x","state":"ACTIVE"}}))) do |provider, _protocol, requests|
        options = CrystalLLM::Support::JSONValue.object(display_name: "shown", name: "files/x")
        provider.upload_file(FIXTURE_PATH, provider_options: options).id.should eq("files/x")

        requests.first.body.should eq(%({"file":{"display_name":"shown","name":"files/x"}}))
      end
    end

    # Addition: `filename:` and `content_type:`, and the type of a JSONL file.
    it "names the file and its type as the caller asks" do
      with_gemini(upload_handler) do |provider, _protocol, requests|
        provider.upload_file(IO::Memory.new(%({"a":1}\n)), filename: "batch.jsonl")
        provider.upload_file(FIXTURE_PATH, filename: "notes.md", content_type: "application/x-notes")

        requests[0].body.should eq(%({"file":{"display_name":"batch.jsonl"}}))
        requests[0].headers["X-Goog-Upload-Header-Content-Type"].should eq("application/jsonl")
        requests[2].body.should eq(%({"file":{"display_name":"notes.md"}}))
        requests[2].headers["X-Goog-Upload-Header-Content-Type"].should eq("application/x-notes")
      end
    end

    # Addition: ruby_llm reads `x-goog-upload-url` and `X-Goog-Upload-URL`.
    it "reads the upload URL whatever the case of its header" do
      with_gemini(upload_handler(upload_url_header: "x-goog-upload-url")) do |provider, _protocol, requests|
        provider.upload_file(FIXTURE_PATH).id.should eq("files/abc")
        requests.size.should eq(2)
      end
    end

    it "raises when Gemini does not hand back an upload URL" do
      with_gemini(upload_handler(upload_url_header: nil)) do |provider, _protocol, requests|
        error = expect_raises(CrystalLLM::Error) { provider.upload_file(FIXTURE_PATH) }

        error.message.should eq("gemini did not return an upload URL")
        requests.size.should eq(1)
      end
    end

    # Addition: ruby_llm's `fetch('file')`.
    it "raises when the upload is answered without a file" do
      with_gemini(upload_handler(%({"done":true}))) do |provider, _protocol, _requests|
        expect_raises(KeyError, /file/) { provider.upload_file(FIXTURE_PATH) }
      end
    end

    # Addition: the connection maps errors through the provider.
    it "maps a failed start through the provider" do
      handler = Handler.new do |context, _count|
        TransportSpec.json(context, 403, %({"error":{"message":"API key not valid"}}))
      end
      with_gemini(handler) do |provider, _protocol, requests|
        error = expect_raises(CrystalLLM::Error, /API key not valid/) { provider.upload_file(FIXTURE_PATH) }

        error.response.try(&.status).should eq(403)
        requests.size.should eq(1)
      end
    end

    # Additions: `await_active`.
    it "waits for a file Gemini is still processing" do
      polls = [file_json("PROCESSING"), file_json("ACTIVE")]
      with_gemini(upload_handler(%({"file":#{file_json("PROCESSING")}}), polls)) do |_provider, protocol, requests|
        file = protocol.upload(FIXTURE_PATH)

        file.status.should eq("ACTIVE")
        file.filename.should eq("clip.mp4")
        requests[2..].map { |request| {request.method, request.resource} }
          .should eq([{"GET", "/v1beta/files/abc"}, {"GET", "/v1beta/files/abc"}])
        requests[2].headers["X-Goog-Api-Key"].should eq("test-key")
      end
    end

    it "raises when Gemini fails to process the file" do
      polls = [file_json("FAILED")]
      with_gemini(upload_handler(%({"file":#{file_json("PROCESSING")}}), polls)) do |_provider, protocol, requests|
        error = expect_raises(CrystalLLM::Error) { protocol.upload(FIXTURE_PATH) }

        error.message.should eq("gemini failed to process files/abc")
        requests.size.should eq(3)
      end
    end

    it "raises when the uploaded file has already failed" do
      with_gemini(upload_handler(%({"file":#{file_json("FAILED")}}))) do |provider, _protocol, requests|
        expect_raises(CrystalLLM::Error, "gemini failed to process files/abc") { provider.upload_file(FIXTURE_PATH) }
        requests.size.should eq(2)
      end
    end

    it "gives up on a file that is processed for too long" do
      polls = [file_json("PROCESSING")]
      with_gemini(upload_handler(%({"file":#{file_json("PROCESSING")}}), polls)) do |_provider, protocol, requests|
        protocol.wait = Time::Span.zero
        error = expect_raises(CrystalLLM::Error) { protocol.upload(FIXTURE_PATH) }

        error.message.should eq("gemini is still processing files/abc")
        requests.size.should eq(2)
      end
    end
  end

  # Addition: `find` through `file_info_url`.
  describe "#find" do
    it "fetches a file by its name or its bare id" do
      handler = Handler.new { |context, _count| TransportSpec.json(context, 200, file_json("ACTIVE")) }
      with_gemini(handler) do |provider, _protocol, requests|
        provider.find_file("files/abc").id.should eq("files/abc")
        provider.find_file("abc").status.should eq("ACTIVE")

        requests.map { |request| {request.method, request.resource} }
          .should eq([{"GET", "/v1beta/files/abc"}, {"GET", "/v1beta/files/abc"}])
        requests.first.headers["X-Goog-Api-Key"].should eq("test-key")
      end
    end
  end

  describe "#download" do
    it "refuses to download a file with no download URI" do
      handler = Handler.new { |context, _count| TransportSpec.json(context, 200, file_json("ACTIVE")) }
      with_gemini(handler) do |provider, _protocol, requests|
        error = expect_raises(CrystalLLM::Error) { provider.download_file("files/abc") }

        error.message.should eq("gemini file has no download URI")
        requests.size.should eq(1)
      end
    end

    it "downloads JSON files without parsing their contents" do
      body = %({"content":"Hello"}\n)
      handler = download_handler("/download/abc?alt=media") { |context| TransportSpec.json(context, 200, body) }
      with_gemini(handler) do |provider, _protocol, requests|
        provider.download_file("abc").should eq(body)

        requests.map(&.resource).should eq(["/v1beta/files/abc", "/download/abc?alt=media"])
        requests.last.method.should eq("GET")
        requests.last.headers["X-Goog-Api-Key"].should eq("test-key")
      end
    end

    # Addition.
    it "returns the bytes of a file that is not text" do
      bytes = Bytes[0x00, 0xff, 0x89, 0x50, 0x4e, 0x47]
      handler = download_handler("/download/abc") do |context|
        context.response.content_type = "application/octet-stream"
        context.response.write(bytes)
      end
      with_gemini(handler) do |provider, _protocol, _requests|
        provider.download_file("files/abc").to_slice.should eq(bytes)
      end
    end

    # Addition.
    it "maps a failed download through the provider" do
      handler = download_handler("/download/abc") do |context|
        TransportSpec.json(context, 404, %({"error":{"message":"File not found"}}))
      end
      with_gemini(handler) do |provider, _protocol, _requests|
        error = expect_raises(CrystalLLM::Error, /File not found/) { provider.download_file("files/abc") }

        error.response.try(&.status).should eq(404)
      end
    end
  end

  # Addition: `Protocols::Files#list_uris`, which Gemini inherits.
  it "does not list files" do
    expect_raises(CrystalLLM::Error, "gemini doesn't support file listing") do
      gemini_provider.list_file_uris("files/")
    end
  end
end
