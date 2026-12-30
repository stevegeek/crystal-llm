# ported from spec/ruby_llm/protocols/files_listing_spec.rb @ ruby_llm 2.3.0
#
# A local server answers the requests webmock stubs upstream, and records of
# uploads are a `StubRecords`.
require "../spec_helper"
require "../support/stub_server"

private alias UploadedFile = CrystalLLM::UploadedFile

private def list(provider : String, context : CrystalLLM::Context) : Iterator(UploadedFile)
  UploadedFile.all(provider: provider, context: context)
end

private def account(provider : CrystalLLM::Provider.class, context : CrystalLLM::Context) : String
  provider.new(context.config).account_identity.not_nil!
end

private SALES = {id: "file-abc123", object: "file", bytes: 175, created_at: 1_613_677_385, expires_at: 1_677_614_202,
                 filename: "salesOverview.pdf", purpose: "assistants", status: "processed"}
private PUPPY = {id: "file-abc456", object: "file", bytes: 140, created_at: 1_613_779_121, expires_at: 1_677_614_202,
                 filename: "puppy.jsonl", purpose: "fine-tune", status: "processed"}
private NO_SUCH_FILE = {error: {message: "No such File object: file_123"}}

private def openai_page(file, has_more : Bool)
  {object: "list", data: [file], first_id: file[:id], last_id: file[:id], has_more: has_more}
end

private DOCUMENT = {id: "file_011CNha8iCJcU1wXNR6q4V8w", created_at: "2025-04-15T18:37:24.100435Z",
                    filename: "document.pdf", mime_type: "application/pdf", size_bytes: 102_400, type: "file",
                    downloadable: false}

private NOTES = {name: "files/abc-123", displayName: "notes.pdf", mimeType: "application/pdf", sizeBytes: "2048",
                 createTime: "2026-12-01T10:00:00Z", expirationTime: "2026-12-03T10:00:00Z", state: "ACTIVE",
                 uri: "https://generativelanguage.googleapis.com/v1beta/files/abc-123"}

private def xai_file(id : String)
  {id: id, object: "file", bytes: 12_345, created_at: 1_762_345_678, expires_at: nil, filename: "document.pdf",
   purpose: ""}
end

private def mistral_file(id : String)
  {id: id, object: "file", bytes: nil, created_at: 1_759_491_994, filename: "batch.jsonl", purpose: "batch",
   sample_type: "batch_result", source: "mistral", num_lines: 2, mimetype: "application/jsonl"}
end

private def dataset(id : String)
  {id: id, name: "ruby", created_at: "2024-01-15T09:30:00Z", updated_at: "2024-01-15T09:30:00Z",
   dataset_type: "embed-input", validation_status: "validated"}
end

private def minimax_file(id : Int64, created_at : Int64)
  {file_id: id, bytes: 5_896_337, created_at: created_at, filename: "#{id}.tar", purpose: "t2a_async_input"}
end

describe CrystalLLM::Protocols::Files do
  describe CrystalLLM::Protocols::OpenAI::Files do
    it "pages after the last file while OpenAI has more" do
      StubServer.with("openai") do |context, stubs|
        first = stubs.on("GET", "/v1/files", openai_page(SALES, true))
        second = stubs.on("GET", "/v1/files?after=file-abc123", openai_page(PUPPY, false))

        files = list("openai", context).to_a

        files.map(&.id).should eq(%w[file-abc123 file-abc456])
        files.first.provider.should eq("openai")
        files.first.filename.should eq("salesOverview.pdf")
        files.first.byte_size.should eq(175)
        files.first.purpose.should eq("assistants")
        files.first.created_at.should eq(Time.unix(1_613_677_385))
        first.count.should eq(1)
        second.count.should eq(1)
      end
    end

    it "fetches only the pages the caller reads" do
      StubServer.with("openai") do |context, stubs|
        stubs.on("GET", "/v1/files", openai_page(SALES, true))
        next_page = stubs.on("GET", "/v1/files?after=file-abc123", openai_page(PUPPY, false))

        list("openai", context).first.id.should eq("file-abc123")
        next_page.count.should eq(0)
      end
    end

    it "deletes a file" do
      StubServer.with("openai") do |context, stubs|
        request = stubs.on("DELETE", "/v1/files/file-abc123", {id: "file-abc123", object: "file", deleted: true})

        UploadedFile.delete("file-abc123", provider: :openai, context: context).should be_nil
        request.count.should eq(1)
      end
    end

    it "deletes a file it was given" do
      StubServer.with("openai") do |context, stubs|
        request = stubs.on("DELETE", "/v1/files/file-abc123", {id: "file-abc123", object: "file", deleted: true})
        file = UploadedFile.new(id: "file-abc123", provider: "openai")

        file.delete(context: context).should be(file)
        request.count.should eq(1)
      end
    end

    it "forgets a deleted file it confirmed earlier in the process" do
      StubServer.with("openai") do |context, stubs|
        key = {"openai", account(CrystalLLM::Providers::OpenAI, context), "file-abc123"}
        CrystalLLM::Protocol::StoredUploads.files.fetch(key) { UploadedFile.new(id: "file-abc123") }
        stubs.on("DELETE", "/v1/files/file-abc123", {id: "file-abc123", object: "file", deleted: true})

        UploadedFile.delete("file-abc123", provider: :openai, context: context)

        rebuilt = UploadedFile.new(id: "file-abc123")
        CrystalLLM::Protocol::StoredUploads.files.fetch(key) { rebuilt }.should be(rebuilt)
      end
    end

    it "tells the application records of uploads about a deleted file" do
      StubServer.with("openai") do |context, stubs|
        StubRecords.use do |records|
          stubs.on("DELETE", "/v1/files/file-abc123", {id: "file-abc123", object: "file", deleted: true})

          UploadedFile.delete("file-abc123", provider: :openai, context: context)

          records.forgotten.should eq(
            [{"file-abc123", "openai", account(CrystalLLM::Providers::OpenAI, context)}])
        end
      end
    end

    it "deletes a file without records of uploads to update" do
      StubServer.with("openai") do |context, stubs|
        CrystalLLM::Protocol::StoredUploads.records.should be_nil
        request = stubs.on("DELETE", "/v1/files/file-abc123", {id: "file-abc123", object: "file", deleted: true})

        UploadedFile.delete("file-abc123", provider: :openai, context: context)

        request.count.should eq(1)
      end
    end

    it "stops at an empty page even when more are promised" do
      StubServer.with("openai") do |context, stubs|
        stubs.on("GET", "/v1/files", {object: "list", data: [] of String, has_more: true})

        list("openai", context).to_a.should be_empty
      end
    end

    it "raises the provider error when a delete fails" do
      StubServer.with("openai") do |context, stubs|
        stubs.on("DELETE", "/v1/files/file_123", NO_SUCH_FILE, status: 404)

        expect_raises(CrystalLLM::Error, "No such File object: file_123") do
          UploadedFile.delete("file_123", provider: :openai, context: context)
        end
      end
    end

    it "forgets a file the provider no longer has and still raises its error" do
      StubServer.with("openai") do |context, stubs|
        StubRecords.use do |records|
          stubs.on("DELETE", "/v1/files/file_123", NO_SUCH_FILE, status: 404)

          expect_raises(CrystalLLM::Error, "No such File object: file_123") do
            UploadedFile.delete("file_123", provider: :openai, context: context)
          end
          records.forgotten.should eq([{"file_123", "openai", account(CrystalLLM::Providers::OpenAI, context)}])
        end
      end
    end

    it "keeps the records of a file it could not delete for another reason" do
      StubServer.with("openai") do |context, stubs|
        StubRecords.use do |records|
          stubs.on("DELETE", "/v1/files/file_123", {error: {message: "Incorrect API key provided"}}, status: 401)

          expect_raises(CrystalLLM::UnauthorizedError) do
            UploadedFile.delete("file_123", provider: :openai, context: context)
          end
          records.forgotten.should be_empty
        end
      end
    end

    it "rejects a storage prefix" do
      StubServer.with("openai") do |context|
        expect_raises(ArgumentError, "OpenAI list does not accept uri") do
          UploadedFile.all(provider: :openai, context: context, uri: "gs://bucket/")
        end
      end
    end
  end

  describe CrystalLLM::Protocols::Anthropic::Files do
    it "pages with after_id and sends the files beta header" do
      StubServer.with("anthropic") do |context, stubs|
        first = stubs.on("GET", "/v1/files?limit=1000", openai_page(DOCUMENT, true))
        second = stubs.on("GET", "/v1/files?limit=1000&after_id=#{DOCUMENT[:id]}",
          openai_page(DOCUMENT.merge(id: "file_2"), false))

        files = list("anthropic", context).to_a

        files.map(&.id).should eq([DOCUMENT[:id], "file_2"])
        files.first.filename.should eq("document.pdf")
        files.first.byte_size.should eq(102_400)
        files.first.mime_type.should eq("application/pdf")
        files.first.downloadable.should be_false
        [first, second].each do |request|
          request.count.should eq(1)
          request.requests.first.headers["anthropic-beta"].should eq("files-api-2025-04-14")
        end
      end
    end

    it "deletes a file with the files beta header" do
      StubServer.with("anthropic") do |context, stubs|
        request = stubs.on("DELETE", "/v1/files/#{DOCUMENT[:id]}", {id: DOCUMENT[:id], type: "file_deleted"})

        UploadedFile.delete(DOCUMENT[:id], provider: :anthropic, context: context)

        request.count.should eq(1)
        request.requests.first.headers["anthropic-beta"].should eq("files-api-2025-04-14")
      end
    end
  end

  describe CrystalLLM::Protocols::Gemini::Files do
    it "pages with pageToken until Gemini returns no token" do
      StubServer.with("gemini") do |context, stubs|
        stubs.on("GET", "/v1beta/files?pageSize=100", {files: [NOTES], nextPageToken: "next"})
        stubs.on("GET", "/v1beta/files?pageSize=100&pageToken=next", {files: [NOTES.merge(name: "files/def-456")]})

        files = list("gemini", context).to_a

        files.map(&.id).should eq(%w[files/abc-123 files/def-456])
        files.first.filename.should eq("notes.pdf")
        files.first.byte_size.should eq(2048)
        files.first.status.should eq("ACTIVE")
        files.first.uri.should eq(NOTES[:uri])
      end
    end

    it "deletes a file by its id or resource name" do
      StubServer.with("gemini") do |context, stubs|
        request = stubs.on("DELETE", "/v1beta/files/abc-123", {} of String => String)

        UploadedFile.delete("abc-123", provider: :gemini, context: context)
        UploadedFile.delete("files/abc-123", provider: :gemini, context: context)

        request.count.should eq(2)
      end
    end

    it "forgets the resource name of a file deleted by its id" do
      StubServer.with("gemini") do |context, stubs|
        StubRecords.use do |records|
          stubs.on("DELETE", "/v1beta/files/abc-123", {} of String => String)

          UploadedFile.delete("abc-123", provider: :gemini, context: context)

          records.forgotten.should eq([{"files/abc-123", "gemini", account(CrystalLLM::Providers::Gemini, context)}])
        end
      end
    end

    it "follows a page token past an empty page" do
      StubServer.with("gemini") do |context, stubs|
        stubs.on("GET", "/v1beta/files?pageSize=100", {files: [] of String, nextPageToken: "next"})
        stubs.on("GET", "/v1beta/files?pageSize=100&pageToken=next", {files: [NOTES]})

        list("gemini", context).map(&.id).to_a.should eq(%w[files/abc-123])
      end
    end

    it "stops when Gemini repeats its page token" do
      StubServer.with("gemini") do |context, stubs|
        stubs.on("GET", "/v1beta/files?pageSize=100", {files: [NOTES], nextPageToken: "next"})
        repeated = stubs.on("GET", "/v1beta/files?pageSize=100&pageToken=next", {files: [NOTES], nextPageToken: "next"})

        list("gemini", context).first(3).to_a.size.should eq(2)
        repeated.count.should eq(1)
      end
    end

    it "stops when Gemini returns a page token it already followed" do
      StubServer.with("gemini") do |context, stubs|
        none = [] of String
        stubs.on("GET", "/v1beta/files?pageSize=100", {files: none, nextPageToken: "first"})
        first = stubs.on("GET", "/v1beta/files?pageSize=100&pageToken=first", {files: none, nextPageToken: "second"})
        stubs.on("GET", "/v1beta/files?pageSize=100&pageToken=second", {files: none, nextPageToken: "first"})

        list("gemini", context).to_a.should be_empty
        first.count.should eq(1)
      end
    end
  end

  describe CrystalLLM::Protocols::XAI::Files do
    it "pages with pagination_token and stops at a short page" do
      StubServer.with("xai") do |context, stubs|
        full = Array.new(100) { |index| xai_file("file_#{index}") }
        stubs.on("GET", "/v1/files?limit=100", {data: full, pagination_token: "tok"})
        stubs.on("GET", "/v1/files?limit=100&pagination_token=tok",
          {data: [xai_file("file_last")], pagination_token: "file_last"})

        files = list("xai", context).to_a

        files.size.should eq(101)
        files.last.id.should eq("file_last")
        files.last.byte_size.should eq(12_345)
        files.last.filename.should eq("document.pdf")
      end
    end

    it "deletes a file" do
      StubServer.with("xai") do |context, stubs|
        request = stubs.on("DELETE", "/v1/files/file_a128090d", {id: "file_a128090d", deleted: true})

        UploadedFile.delete("file_a128090d", provider: :xai, context: context)

        request.count.should eq(1)
      end
    end
  end

  describe CrystalLLM::Protocols::Mistral::Files do
    it "pages by page number while pages come back full" do
      StubServer.with("mistral") do |context, stubs|
        full = Array.new(100) { |index| mistral_file("file-#{index}") }
        stubs.on("GET", "/v1/files?page=0&page_size=100", {data: full, object: "list"})
        stubs.on("GET", "/v1/files?page=1&page_size=100", {data: [mistral_file("last")], object: "list", total: 101})

        files = list("mistral", context).to_a

        files.size.should eq(101)
        files.last.id.should eq("last")
        files.last.mime_type.should eq("application/jsonl")
        files.last.purpose.should eq("batch")
      end
    end
  end

  describe CrystalLLM::Protocols::OpenRouter::Files do
    notes = {_shape: "openrouter", id: "or_file_example", type: "file", filename: "meeting-notes.txt",
             mime_type: "text/plain", size_bytes: 65, created_at: "2026-08-04T17:06:42.000Z", downloadable: false}

    it "pages with the cursor OpenRouter returns" do
      StubServer.with("openrouter") do |context, stubs|
        stubs.on("GET", "/api/v1/files?limit=1000",
          {_shape: "openrouter", data: [notes], has_more: true, cursor: "example-next-page-cursor"})
        stubs.on("GET", "/api/v1/files?limit=1000&cursor=example-next-page-cursor",
          {_shape: "openrouter", data: [notes.merge(id: "or_file_2")], has_more: false, cursor: nil})

        files = list("openrouter", context).to_a

        files.map(&.id).should eq(%w[or_file_example or_file_2])
        files.first.filename.should eq("meeting-notes.txt")
        files.first.byte_size.should eq(65)
        files.first.mime_type.should eq("text/plain")
      end
    end

    it "deletes a file" do
      StubServer.with("openrouter") do |context, stubs|
        request = stubs.on("DELETE", "/api/v1/files/or_file_example", {id: "or_file_example", type: "file_deleted"})

        UploadedFile.delete("or_file_example", provider: :openrouter, context: context)

        request.count.should eq(1)
      end
    end
  end

  describe CrystalLLM::Protocols::Perplexity::Files do
    it "pages batch files with after_id" do
      StubServer.with("perplexity") do |context, stubs|
        batch = {id: "file_01M5FP1KVAMZBDAPV8KXYR8478", object: "file", filename: "anthropic.jsonl", purpose: "batch"}
        stubs.on("GET", "/v1/files?limit=100", {object: "list", has_more: true, last_id: batch[:id], data: [batch]})
        stubs.on("GET", "/v1/files?limit=100&after_id=#{batch[:id]}",
          {object: "list", has_more: false, data: [] of String})

        list("perplexity", context).map(&.filename).to_a.should eq(["anthropic.jsonl"])
      end
    end

    it "deletes a batch file" do
      StubServer.with("perplexity") do |context, stubs|
        request = stubs.on("DELETE", "/v1/files/file_1", {id: "file_1", object: "file", deleted: true})

        UploadedFile.delete("file_1", provider: :perplexity, context: context)

        request.count.should eq(1)
      end
    end

    it "refuses to delete a file an Agent response generated" do
      StubServer.with("perplexity") do |context|
        expect_raises(CrystalLLM::Error, "Perplexity does not support deleting response files") do
          UploadedFile.delete("resp_1/files/file_1", provider: :perplexity, context: context)
        end
      end
    end
  end

  describe CrystalLLM::Protocols::Cohere::Datasets do
    it "pages by offset while pages come back full" do
      StubServer.with("cohere") do |context, stubs|
        full = Array.new(100) { |index| dataset("dataset_#{index}") }
        stubs.on("GET", "/v1/datasets?limit=100&offset=0", {datasets: full})
        stubs.on("GET", "/v1/datasets?limit=100&offset=100", {datasets: [] of String})

        files = list("cohere", context).to_a

        files.size.should eq(100)
        files.first.id.should eq("dataset_0")
        files.first.purpose.should eq("embed-input")
        files.first.status.should eq("validated")
        files.first.filename.should eq("ruby.jsonl")
      end
    end

    it "stops after a short page" do
      StubServer.with("cohere") do |context, stubs|
        stubs.on("GET", "/v1/datasets?limit=100&offset=0", {datasets: [dataset("dataset_0")]})

        list("cohere", context).map(&.id).to_a.should eq(["dataset_0"])
      end
    end

    it "deletes a dataset" do
      StubServer.with("cohere") do |context, stubs|
        request = stubs.on("DELETE", "/v1/datasets/dataset_ruby", {} of String => String)

        UploadedFile.delete("dataset_ruby", provider: :cohere, context: context)

        request.count.should eq(1)
      end
    end
  end

  describe CrystalLLM::Protocols::ElevenLabs::Assets do
    it "pages with next_cursor while ElevenLabs has more" do
      StubServer.with("elevenlabs") do |context, stubs|
        intro = {asset_id: "5xM2KqOnZyce22SPZ9d4", name: "podcast-intro.mp3", mime_type: "audio/mpeg",
                 created_at_unix: 1_721_520_000, content_url: "https://assets.example.test/content"}
        processing = intro.merge(asset_id: "asset_2", content_url: nil)
        stubs.on("GET", "/v1/assets?page_size=100",
          {assets: [intro], next_cursor: "eyJvZmZzZXQiOjEwfQ", has_more: true})
        stubs.on("GET", "/v1/assets?page_size=100&cursor=eyJvZmZzZXQiOjEwfQ",
          {assets: [processing], next_cursor: nil, has_more: false})

        files = list("elevenlabs", context).to_a

        files.map(&.id).should eq(%w[5xM2KqOnZyce22SPZ9d4 asset_2])
        files.map(&.status).should eq(%w[ready processing])
      end
    end

    it "deletes an asset" do
      StubServer.with("elevenlabs") do |context, stubs|
        request = stubs.on("DELETE", "/v1/assets/asset_2", status: 204)

        UploadedFile.delete("asset_2", provider: :elevenlabs, context: context)

        request.count.should eq(1)
      end
    end

    it "leaves the records of uploads alone, since it keeps none for an account" do
      StubServer.with("elevenlabs") do |context, stubs|
        StubRecords.use do |records|
          stubs.on("DELETE", "/v1/assets/asset_2", status: 204)

          UploadedFile.delete("asset_2", provider: :elevenlabs, context: context)

          records.forgotten.should be_empty
        end
      end
    end
  end

  describe CrystalLLM::Protocols::MiniMax::Files do
    success = {status_code: 0, status_msg: "success"}

    it "lists the files of every purpose" do
      StubServer.with("minimax") do |context, stubs|
        files = [minimax_file(297_990_555_456_011, 1_699_964_873), minimax_file(297_990_555_456_911, 1_700_469_398)]
        stubs.on("GET", "/v1/files/list", {files: files, base_resp: success})

        listed = list("minimax", context).to_a

        listed.map(&.id).should eq(%w[297990555456011 297990555456911])
        listed.first.byte_size.should eq(5_896_337)
        listed.first.purpose.should eq("t2a_async_input")
        listed.first.downloadable.should be_false
      end
    end

    it "fetches nothing until the list is read" do
      StubServer.with("minimax") do |context, stubs|
        request = stubs.on("GET", "/v1/files/list", {files: [] of String, base_resp: success})

        list("minimax", context).first(0).to_a

        request.count.should eq(0)
      end
    end

    it "deletes a file with the purpose MiniMax reports for it" do
      StubServer.with("minimax") do |context, stubs|
        file = minimax_file(297_990_555_456_011, 1_699_964_873)
        stubs.on("GET", "/v1/files/retrieve?file_id=297990555456011", {file: file, base_resp: success})
        request = stubs.on("POST", "/v1/files/delete", {file_id: 297_990_555_456_011, base_resp: success})

        UploadedFile.delete("297990555456011", provider: :minimax, context: context)

        request.count.should eq(1)
        request.requests.first.body.should eq(%({"file_id":297990555456011,"purpose":"t2a_async_input"}))
      end
    end

    it "raises the error MiniMax reports in base_resp" do
      StubServer.with("minimax") do |context, stubs|
        stubs.on("GET", "/v1/files/list", {base_resp: {status_code: 2049, status_msg: "invalid api key"}})

        expect_raises(CrystalLLM::Error, /invalid api key/) { list("minimax", context).to_a }
      end
    end
  end

  describe CrystalLLM::Protocols::ZAI::Files do
    it "refuses to list or delete files" do
      StubServer.with("zai") do |context|
        expect_raises(CrystalLLM::Error, "Z.ai does not support listing uploaded files") do
          UploadedFile.all(provider: :zai, context: context).to_a
        end
        expect_raises(CrystalLLM::Error, "Z.ai does not support deleting uploaded files") do
          UploadedFile.delete("file_1", provider: :zai, context: context)
        end
      end
    end
  end

  it "refuses providers without a Files API" do
    StubServer.with("ollama") do |context|
      expect_raises(CrystalLLM::Error, "ollama doesn't support file listing") do
        UploadedFile.all(provider: :ollama, context: context)
      end
      expect_raises(CrystalLLM::Error, "ollama doesn't support file deletion") do
        UploadedFile.delete("file_1", provider: :ollama, context: context)
      end
    end
  end
end
