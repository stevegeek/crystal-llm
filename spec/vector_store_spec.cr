# ported from spec/ruby_llm/vector_store_spec.rb @ ruby_llm 2.3.0
#
# A local server answers the requests webmock stubs upstream, xAI's
# Management API under "/management". A provider ruby_llm doubles is a
# subclass whose answers are scripted. What ruby_llm asserts on the
# `Faraday::Multipart::FilePart` it builds is read from the request.
require "./spec_helper"
require "./support/stub_server"

private alias VectorStore = CrystalLLM::VectorStore
private alias Document = CrystalLLM::VectorStore::Document

private FIXTURE_PATH = File.expand_path("fixtures/ruby.txt", __DIR__)
private EMPTY        = {} of String => String

# A provider whose vector store answers are scripted.
private class ScriptedStores < CrystalLLM::Provider
  property listings = [] of Array(Document)
  getter listed = 0
  getter removed = [] of {String, String}

  def api_base : String
    "http://127.0.0.1:9"
  end

  def headers : Hash(String, String)
    {} of String => String
  end

  def find_vector_store(id : String) : VectorStore
    VectorStore.new(id: "vs_1", name: "Docs", document_count: 1, byte_size: 10, metadata: json_hash(%({"id": "vs_1"})))
  end

  def list_vector_store_documents(store_id : String) : Array(Document)
    @listed += 1
    listings[{@listed, listings.size}.min - 1]
  end

  def remove_vector_store_document(store_id : String, document_id : String) : Nil
    @removed << {store_id, document_id}
  end
end

# An OpenAI provider that cannot delete files.
private class UndeletableFiles < CrystalLLM::Providers::OpenAI
  protocol :vector_stores, CrystalLLM::Protocols::OpenAI::VectorStores

  def delete_file(file_id : String) : CrystalLLM::Transport::Response?
    raise CrystalLLM::Error.new("connection reset")
  end
end

# An IO that cannot rewind.
private class OneWayIO < IO
  def initialize(text : String)
    @io = IO::Memory.new(text)
  end

  def read(slice : Bytes) : Int32
    @io.read(slice)
  end

  def write(slice : Bytes) : Nil
    raise IO::Error.new("read only")
  end
end

private class QuickImports < CrystalLLM::Protocols::Gemini::FileSearchStores
  class_property timeout = 1.minute
  class_property naps = 0

  private def operation_poll_interval : Time::Span
    QuickImports.naps += 1
    Time::Span.zero
  end

  private def operation_timeout : Time::Span
    QuickImports.timeout
  end
end

private def document(status : String) : Document
  Document.new(id: "doc-#{status}", filename: "#{status}.txt", status: status)
end

private def scripted(*listings : Array(Document)) : {ScriptedStores, VectorStore}
  provider = ScriptedStores.new(CrystalLLM.config)
  provider.listings = listings.to_a
  {provider, VectorStore.new(id: "vs_1", provider: "openai", provider_instance: provider)}
end

private def store_on(slug : String, id : String, context : CrystalLLM::Context) : VectorStore
  VectorStore.new(id: id, provider_instance: CrystalLLM::Provider.resolve!(slug).new(context.config))
end

private def openai_store(& : VectorStore, StubServer::Stubs ->) : Nil
  StubServer.with("openai") { |context, stubs| yield store_on("openai", "vs_abc123", context), stubs }
end

private def error_body(message : String)
  {error: {message: message}}
end

private def j(value) : JSON::Any
  JSON.parse(value.to_json)
end

private def requested?(stubs : StubServer::Stubs, method : String, path : Regex) : Bool
  stubs.requests.any? { |request| request.method == method && request.resource.matches?(path) }
end

describe CrystalLLM::VectorStore do
  describe "#wait" do
    it "polls until no document is processing" do
      provider, store = scripted([document("processing")], [document("ready")])

      store.wait(interval: 0).should be(store)
      provider.listed.should eq(2)
    end

    it "keeps polling until the listing catches up with the store count" do
      provider, store = scripted([] of Document, [document("ready")])

      store.wait(interval: 0)

      store.name.should eq("Docs")
      store.document_count.should eq(1)
      store.byte_size.should eq(10)
      store.metadata.should eq(json_hash(%({"id": "vs_1"})))
      provider.listed.should eq(2)
    end

    it "raises when a document fails to index" do
      failed = Document.new(id: "doc", filename: "bad.bin", status: "failed", error: "unsupported file")
      _, store = scripted([failed])

      expect_raises(CrystalLLM::Error, "bad.bin: unsupported file failed to index in vs_1") { store.wait }
    end

    it "raises once the timeout passes" do
      _, store = scripted([document("processing")])

      expect_raises(CrystalLLM::Error, "vs_1 is still indexing after 0 seconds") { store.wait(timeout: 0) }
    end

    it "removes a document given as an object or an id" do
      provider, store = scripted([] of Document)

      store.remove(document("ready")).remove("doc-2")

      provider.removed.should eq([{"vs_1", "doc-ready"}, {"vs_1", "doc-2"}])
    end
  end

  describe CrystalLLM::VectorStore::Document do
    it "answers one predicate per status" do
      document("ready").ready?.should be_true
      document("ready").processing?.should be_false
      document("ready").failed?.should be_false
    end

    it "rejects an unknown status" do
      expect_raises(ArgumentError, /Unknown document status/) { document("done") }
    end
  end

  it "keeps an empty Hash when the provider sent no data" do
    VectorStore.new(id: "vs_1").metadata.should be_empty
    document("ready").metadata.should be_empty
  end

  it "inspects as one line" do
    store = VectorStore.new(id: "vs_1", provider: "openai", name: "Docs", document_count: 2)

    store.inspect
      .should eq(%(#<CrystalLLM::VectorStore id: "vs_1", provider: "openai", name: "Docs", document_count: 2>))
    document("ready").inspect
      .should eq(%(#<CrystalLLM::VectorStore::Document id: "doc-ready", filename: "ready.txt", status: "ready">))
  end

  it "uses the provider of the default model when none is given" do
    StubServer.with("openai") do |context, stubs|
      context.config.default_model = "gpt-5.4"
      request = stubs.on("GET", "/v1/vector_stores/vs_1", {id: "vs_1", name: "Docs"})

      VectorStore.find("vs_1", context: context).provider.should eq("openai")
      request.count.should eq(1)
    end
  end

  it "sends every create and add once, never retried" do
    creates = {"openai" => "/v1/vector_stores", "gemini" => "/v1beta/fileSearchStores", "mistral" => "/v1/libraries",
               "xai" => "/management/v1/collections"}
    adds = {"openai"  => "/v1/vector_stores/store_1/files",
            "gemini"  => "/v1beta/fileSearchStores/store_1:importFile",
            "mistral" => "/v1/libraries/store_1/documents",
            "xai"     => "/management/v1/collections/store_1/documents/file_1"}
    creates.each_key do |slug|
      StubServer.with(slug) do |context, stubs|
        context.config.max_retries = 2
        context.config.retry_interval = 0.0
        context.config.xai_management_api_key = "management-key"
        stubs.on("POST", "/v1/files", {id: "file_1"})
        stubs.on("DELETE", "/v1/files/file_1", {deleted: true})
        stubs.on("POST", "/upload/v1beta/files", headers: {"X-Goog-Upload-URL" => "#{stubs.base}/session"})
        stubs.on("POST", "/session", {file: {name: "files/file_1", state: "ACTIVE"}})
        stubs.on("DELETE", "/v1beta/files/file_1", EMPTY)
        create = stubs.on("POST", creates[slug], error_body("down"), status: 503)
        add = stubs.on("POST", adds[slug], error_body("down"), status: 503)
        provider = CrystalLLM::Provider.resolve!(slug).new(context.config)

        expect_raises(CrystalLLM::ServiceUnavailableError) { provider.create_vector_store("Docs") }
        expect_raises(CrystalLLM::ServiceUnavailableError) do
          provider.add_vector_store_document("store_1", FIXTURE_PATH)
        end
        create.count.should eq(1)
        add.count.should eq(1)
      end
    end
  end

  it "raises for a provider without vector stores" do
    StubServer.with("anthropic") do |context|
      expect_raises(CrystalLLM::Error, "anthropic doesn't support vector stores") do
        VectorStore.all(provider: :anthropic, context: context)
      end
    end
  end

  describe "on OpenAI" do
    store_body = {id: "vs_abc123", object: "vector_store", created_at: 1_699_061_776, name: "Handbook",
                  usage_bytes: 139_920, status: "completed",
                  file_counts: {in_progress: 0, completed: 3, failed: 0, cancelled: 0, total: 3}}
    completed = {object: "list", has_more: false,
                 data: [{id: "file-1", object: "vector_store.file", status: "completed"}]}

    it "creates a store with provider options" do
      StubServer.with("openai") do |context, stubs|
        request = stubs.on("POST", "/v1/vector_stores", store_body)

        store = VectorStore.create("Handbook", provider: :openai, context: context,
          provider_options: {expires_after: {anchor: "last_active_at", days: 7}})

        request.body.should eq(j({name: "Handbook", expires_after: {anchor: "last_active_at", days: 7}}))
        store.id.should eq("vs_abc123")
        store.provider.should eq("openai")
        store.name.should eq("Handbook")
        store.created_at.should eq(Time.unix(1_699_061_776))
        store.document_count.should eq(3)
        store.byte_size.should eq(139_920)
      end
    end

    it "lists every page of stores" do
      StubServer.with("openai") do |context, stubs|
        stubs.on("GET", "/v1/vector_stores?limit=100",
          {object: "list", data: [store_body], last_id: "vs_abc123", has_more: true})
        stubs.on("GET", "/v1/vector_stores?limit=100&after=vs_abc123",
          {object: "list", data: [store_body.merge(id: "vs_def456")], last_id: "vs_def456", has_more: false})

        VectorStore.all(provider: :openai, context: context).map(&.id).should eq(%w[vs_abc123 vs_def456])
      end
    end

    it "uploads a file and attaches it with attributes" do
      openai_store do |store, stubs|
        upload = stubs.on("POST", "/v1/files", {id: "file-abc123", object: "file", bytes: 120, filename: "ruby.txt"})
        attach = stubs.on("POST", "/v1/vector_stores/vs_abc123/files",
          {id: "file-abc123", object: "vector_store.file", usage_bytes: 1234, created_at: 1_698_107_661,
           vector_store_id: "vs_abc123", status: "in_progress", last_error: nil,
           attributes: {team: "support", year: 2026}})

        document = store.add(FIXTURE_PATH, attributes: {team: "support", year: 2026})

        upload.requests.first.body.should contain(%(name="purpose"))
        upload.requests.first.body.should contain("assistants")
        attach.body.should eq(j({file_id: "file-abc123", attributes: {team: "support", year: 2026}}))
        document.id.should eq("file-abc123")
        document.filename.should eq("ruby.txt")
        document.status.should eq("processing")
        document.created_at.should eq(Time.unix(1_698_107_661))
        document.attributes.should eq(json_hash(%({"team": "support", "year": 2026})))
      end
    end

    it "deletes the uploaded file when attaching it fails" do
      openai_store do |store, stubs|
        stubs.on("POST", "/v1/files", {id: "file-abc123", filename: "ruby.txt"})
        stubs.on("POST", "/v1/vector_stores/vs_abc123/files", error_body("No vector store found"), status: 404)
        cleanup = stubs.on("DELETE", "/v1/files/file-abc123", {deleted: true})

        expect_raises(CrystalLLM::Error) { store.add(FIXTURE_PATH) }
        cleanup.count.should eq(1)
      end
    end

    it "keeps the attach error when deleting the uploaded file fails too" do
      openai_store do |store, stubs|
        stubs.on("POST", "/v1/files", {id: "file-abc123", filename: "ruby.txt"})
        stubs.on("POST", "/v1/vector_stores/vs_abc123/files", error_body("No vector store found"), status: 404)
        stubs.on("DELETE", "/v1/files/file-abc123", error_body("x"), status: 503)

        log = capture_log do
          expect_raises(CrystalLLM::Error, "No vector store found") { store.add(FIXTURE_PATH) }
        end
        log.should match(/Could not clean up file-abc123/)
      end
    end

    it "deletes nothing when the upload fails" do
      openai_store do |store, stubs|
        stubs.on("POST", "/v1/files", error_body("down"), status: 500)

        expect_raises(CrystalLLM::ServerError) { store.add(FIXTURE_PATH) }
        requested?(stubs, "DELETE", /files/).should be_false
      end
    end

    it "treats a file that is already gone as removed" do
      openai_store do |store, stubs|
        stubs.on("DELETE", "/v1/vector_stores/vs_abc123/files/file-1", {deleted: true})
        stubs.on("DELETE", "/v1/files/file-1", error_body("No such File"), status: 404)

        store.remove("file-1").should be(store)
      end
    end

    it "keeps the file of a document the store does not hold" do
      openai_store do |store, stubs|
        stubs.on("DELETE", "/v1/vector_stores/vs_abc123/files/file-1", error_body("No file found"), status: 404)

        expect_raises(CrystalLLM::Error, "No file found") { store.remove("file-1") }
        requested?(stubs, "DELETE", /\A\/v1\/files/).should be_false
      end
    end

    it "rejects document ids that are not one path segment" do
      openai_store do |store, stubs|
        ["..", ".", "", "file-1/x", "..#x", "..?x=1"].each do |id|
          expect_raises(ArgumentError, /is not a document id/) { store.remove(id) }
        end
        stubs.requests.should be_empty
      end
    end

    it "deletes no file unless the provider confirms the detach" do
      openai_store do |store, stubs|
        stubs.on("DELETE", "/v1/vector_stores/vs_abc123/files/file-1", status: 302)

        expect_raises(CrystalLLM::Error, /was not deleted \(HTTP 302\)/) { store.remove("file-1") }
        requested?(stubs, "DELETE", /\A\/v1\/files/).should be_false
      end
    end

    it "keeps an upload whose attach outcome is unknown" do
      openai_store do |store, stubs|
        stubs.on("POST", "/v1/files", {id: "file-abc123", filename: "ruby.txt"})
        stubs.in_turn("POST", "/v1/vector_stores/vs_abc123/files", [StubServer.dropped])

        expect_raises(CrystalLLM::ConnectionError) { store.add(FIXTURE_PATH) }
        requested?(stubs, "DELETE", /files/).should be_false
      end
    end

    it "raises other errors while detaching a document" do
      openai_store do |store, stubs|
        stubs.on("DELETE", "/v1/vector_stores/vs_abc123/files/file-1", error_body("Forbidden"), status: 403)

        expect_raises(CrystalLLM::ForbiddenError) { store.remove("file-1") }
        requested?(stubs, "DELETE", /\A\/v1\/files/).should be_false
      end
    end

    it "raises other errors while deleting a file" do
      openai_store do |store, stubs|
        stubs.on("DELETE", "/v1/vector_stores/vs_abc123/files/file-1", {deleted: true})
        stubs.on("DELETE", "/v1/files/file-1", error_body("Forbidden"), status: 403)

        expect_raises(CrystalLLM::ForbiddenError) { store.remove("file-1") }
      end
    end

    it "raises when the provider does not confirm the file delete" do
      openai_store do |store, stubs|
        stubs.on("DELETE", "/v1/vector_stores/vs_abc123/files/file-1", {deleted: true})
        stubs.on("DELETE", "/v1/files/file-1", status: 302)

        expect_raises(CrystalLLM::Error, "file-1 was not deleted (HTTP 302)") { store.remove("file-1") }
      end
    end

    it "raises an error without a response while deleting a file" do
      StubServer.with("openai") do |context, stubs|
        stubs.on("DELETE", "/v1/vector_stores/vs_abc123/files/file-1", {deleted: true})
        store = VectorStore.new(id: "vs_abc123", provider_instance: UndeletableFiles.new(context.config))

        expect_raises(CrystalLLM::Error, "connection reset") { store.remove("file-1") }
      end
    end

    it "reads failed documents with their error" do
      openai_store do |store, stubs|
        stubs.on("GET", "/v1/vector_stores/vs_abc123/files?limit=100",
          {object: "list", has_more: false, data: [
            {id: "file-1", object: "vector_store.file", status: "failed", usage_bytes: 0,
             last_error: {code: "unsupported_file", message: "Unsupported file type"}},
          ]})

        document = store.documents.first
        document.status.should eq("failed")
        document.error.should eq("Unsupported file type")
      end
    end

    it "removes a document and the file behind it" do
      openai_store do |store, stubs|
        detach = stubs.on("DELETE", "/v1/vector_stores/vs_abc123/files/file-1",
          {id: "file-1", object: "vector_store.file.deleted", deleted: true})
        file = stubs.on("DELETE", "/v1/files/file-1", {id: "file-1", deleted: true})

        store.remove("file-1")

        {detach.count, file.count}.should eq({1, 1})
      end
    end

    it "stops chats reusing the file removed with a document" do
      StubServer.with("openai") do |context, stubs|
        stubs.on("DELETE", "/v1/vector_stores/vs_abc123/files/file-gone", {deleted: true})
        stubs.on("DELETE", "/v1/files/file-gone", {id: "file-gone", deleted: true})
        provider = CrystalLLM::Providers::OpenAI.new(context.config)
        CrystalLLM::Protocol::StoredUploads.deleted?(provider, "file-gone").should be_false

        VectorStore.new(id: "vs_abc123", provider_instance: provider).remove("file-gone")

        CrystalLLM::Protocol::StoredUploads.deleted?(provider, "file-gone").should be_true
      end
    end

    it "deletes the store with its files" do
      openai_store do |store, stubs|
        stubs.on("GET", "/v1/vector_stores/vs_abc123/files?limit=100", completed)
        file = stubs.on("DELETE", "/v1/files/file-1", {id: "file-1", deleted: true})
        request = stubs.on("DELETE", "/v1/vector_stores/vs_abc123",
          {id: "vs_abc123", object: "vector_store.deleted", deleted: true})

        store.delete

        {file.count, request.count}.should eq({1, 1})
      end
    end

    it "tries every file after the store is gone and names the ones left" do
      openai_store do |store, stubs|
        stubs.on("GET", "/v1/vector_stores/vs_abc123/files?limit=100",
          {object: "list", has_more: false,
           data: [{id: "file-1", object: "vector_store.file", status: "completed"},
                  {id: "file-2", object: "vector_store.file", status: "completed"}]})
        stubs.on("DELETE", "/v1/vector_stores/vs_abc123", {deleted: true})
        stubs.on("DELETE", "/v1/files/file-1", error_body("x"), status: 503)
        second = stubs.on("DELETE", "/v1/files/file-2", {deleted: true})

        log = capture_log do
          expect_raises(CrystalLLM::Error, "Deleted vs_abc123, but not its files file-1") { store.delete }
        end
        second.count.should eq(1)
        log.should match(/Could not delete file-1/)
      end
    end

    it "names a file whose delete the provider does not confirm" do
      openai_store do |store, stubs|
        stubs.on("GET", "/v1/vector_stores/vs_abc123/files?limit=100", completed)
        stubs.on("DELETE", "/v1/vector_stores/vs_abc123", {deleted: true})
        stubs.on("DELETE", "/v1/files/file-1", status: 302)

        expect_raises(CrystalLLM::Error, "Deleted vs_abc123, but not its files file-1") { store.delete }
      end
    end

    it "keeps the files when the provider refuses to delete the store" do
      openai_store do |store, stubs|
        stubs.on("GET", "/v1/vector_stores/vs_abc123/files?limit=100", completed)
        stubs.on("DELETE", "/v1/vector_stores/vs_abc123", error_body("Forbidden"), status: 403)

        expect_raises(CrystalLLM::ForbiddenError) { store.delete }
        requested?(stubs, "DELETE", /\A\/v1\/files/).should be_false
      end
    end
  end

  describe "on Azure" do
    it "uses the Azure OpenAI v1 vector store endpoints" do
      StubServer.with("azure") do |context, stubs|
        context.config.azure_api_base = stubs.base
        request = stubs.on("GET", "/openai/v1/vector_stores/vs_1", {id: "vs_1", object: "vector_store", name: "Docs"})

        VectorStore.find("vs_1", provider: :azure, context: context).name.should eq("Docs")
        request.count.should eq(1)
      end
    end
  end

  describe "on Gemini" do
    document_name = "fileSearchStores/handbook-123/documents/ruby-abc"
    document_body = {name: document_name, displayName: "ruby.txt",
                     customMetadata: [j({key: "team", stringValue: "support"}), j({key: "year", numericValue: 2026}),
                                      j({key: "tags", stringListValue: {values: %w[a b]}})],
                     state: "STATE_ACTIVE", sizeBytes: "120", mimeType: "text/plain", createTime: "2026-12-18T10:00:00Z"}
    operation = "fileSearchStores/handbook-123/operations/op-1"

    # Stubs the upload of a file that becomes "files/abc".
    upload = ->(stubs : StubServer::Stubs) do
      stubs.on("POST", "/upload/v1beta/files", headers: {"X-Goog-Upload-URL" => "#{stubs.base}/session"})
      stubs.on("POST", "/session", {file: {name: "files/abc", displayName: "ruby.txt", state: "ACTIVE"}})
    end

    it "creates a store from its display name" do
      StubServer.with("gemini") do |context, stubs|
        request = stubs.on("POST", "/v1beta/fileSearchStores",
          {name: "fileSearchStores/handbook-123", displayName: "Handbook", createTime: "2026-12-18T10:00:00Z",
           activeDocumentsCount: "2", pendingDocumentsCount: "1", sizeBytes: "2048"})

        created = VectorStore.create("Handbook", provider: :gemini, context: context)

        request.body.should eq(j({displayName: "Handbook"}))
        created.id.should eq("fileSearchStores/handbook-123")
        created.name.should eq("Handbook")
        created.document_count.should eq(3)
        created.byte_size.should eq(2048)
      end
    end

    it "imports an uploaded file and waits for the operation" do
      StubServer.with("gemini") do |context, stubs|
        upload.call(stubs)
        import = stubs.on("POST", "/v1beta/fileSearchStores/handbook-123:importFile",
          {name: operation, done: true,
           response: {parent: "fileSearchStores/handbook-123", documentName: document_name}})
        stubs.on("GET", "/v1beta/#{document_name}", document_body)
        staged = stubs.on("DELETE", "/v1beta/files/abc", EMPTY)

        document = store_on("gemini", "fileSearchStores/handbook-123", context)
          .add(FIXTURE_PATH, attributes: {team: "support", year: 2026, tags: %w[a b]})

        import.body.should eq(j({fileName: "files/abc", customMetadata: document_body[:customMetadata]}))
        staged.count.should eq(1)
        document.id.should eq(document_name)
        document.status.should eq("ready")
        document.filename.should eq("ruby.txt")
        document.byte_size.should eq(120)
        document.attributes.should eq(json_hash(%({"team": "support", "year": 2026, "tags": ["a", "b"]})))
      end
    end

    it "lists stores and accepts bare store and document ids" do
      StubServer.with("gemini") do |context, stubs|
        upload.call(stubs)
        stubs.on("GET", "/v1beta/fileSearchStores?pageSize=20",
          {fileSearchStores: [{name: "fileSearchStores/handbook-123", displayName: "Handbook"}]})
        import = stubs.on("POST", "/v1beta/fileSearchStores/handbook-123:importFile",
          {name: operation, done: true, response: {documentName: "ruby-abc"}})
        stubs.on("GET", "/v1beta/#{document_name}", document_body)
        stubs.on("DELETE", "/v1beta/files/abc", EMPTY)

        VectorStore.all(provider: :gemini, context: context).map(&.name).should eq(["Handbook"])
        store_on("gemini", "handbook-123", context).add(FIXTURE_PATH).ready?.should be_true
        import.body.should eq(j({fileName: "files/abc"}))
      end
    end

    it "gives up on an import that outlasts the timeout, and keeps the staged upload while it may still finish" do
      StubServer.with("gemini") do |context, stubs|
        upload.call(stubs)
        stubs.on("POST", "/v1beta/fileSearchStores/handbook-123:importFile", {name: operation})
        QuickImports.timeout = Time::Span.zero
        imports = QuickImports.new(CrystalLLM::Providers::Gemini.new(context.config))

        expect_raises(CrystalLLM::Error, /still importing/) do
          imports.add_vector_store_document("handbook-123", FIXTURE_PATH)
        end
        requested?(stubs, "DELETE", /files/).should be_false
      end
    end

    it "polls a failed import until it is done and deletes the staged upload" do
      StubServer.with("gemini") do |context, stubs|
        upload.call(stubs)
        stubs.on("POST", "/v1beta/fileSearchStores/handbook-123:importFile", {name: operation})
        stubs.on("GET", "/v1beta/#{operation}",
          {name: operation, done: true, error: {code: 3, message: "Unsupported MIME type"}})
        staged = stubs.on("DELETE", "/v1beta/files/abc", EMPTY)
        QuickImports.timeout = 1.minute
        QuickImports.naps = 0
        imports = QuickImports.new(CrystalLLM::Providers::Gemini.new(context.config))

        expect_raises(CrystalLLM::Error, "Unsupported MIME type") do
          imports.add_vector_store_document("fileSearchStores/handbook-123", FIXTURE_PATH)
        end
        QuickImports.naps.should eq(1)
        staged.count.should eq(1)
      end
      CrystalLLM::Protocols::Gemini::FileSearchStores::OPERATION_POLL_INTERVAL.should eq(2)
    end

    it "checks attributes before uploading anything, and rejects those the metadata cannot carry" do
      StubServer.with("gemini") do |context, stubs|
        store = store_on("gemini", "fileSearchStores/handbook-123", context)

        expect_raises(ArgumentError, /draft must be a string, a number, or a list of strings/) do
          store.add(FIXTURE_PATH, attributes: {draft: true})
        end
        expect_raises(ArgumentError, /years must be a list of strings/) do
          store.add(FIXTURE_PATH, attributes: {years: [2025, 2026]})
        end
        stubs.requests.should be_empty
      end
    end

    it "rejects a document from another store" do
      StubServer.with("gemini") do |context, stubs|
        store = store_on("gemini", "fileSearchStores/handbook-123", context)

        expect_raises(ArgumentError, /not a document in fileSearchStores\/handbook-123/) do
          store.remove("fileSearchStores/other-456/documents/ruby-abc")
        end
        ["https://example.com/#{document_name}", "#{document_name}/x",
         "fileSearchStores/handbook-123/documents/..", ".."].each do |id|
          expect_raises(ArgumentError) { store.remove(id) }
        end
        stubs.requests.should be_empty
      end
    end

    it "pages through documents" do
      StubServer.with("gemini") do |context, stubs|
        path = "/v1beta/fileSearchStores/handbook-123/documents?pageSize=20"
        stubs.on("GET", path, {documents: [document_body.merge(state: "STATE_PENDING")], nextPageToken: "next"})
        stubs.on("GET", "#{path}&pageToken=next", {documents: [document_body]})

        store_on("gemini", "fileSearchStores/handbook-123", context).documents.map(&.status)
          .should eq(%w[processing ready])
      end
    end

    it "force-deletes stores and documents" do
      StubServer.with("gemini") do |context, stubs|
        document = stubs.on("DELETE", "/v1beta/#{document_name}?force=true", EMPTY)
        request = stubs.on("DELETE", "/v1beta/fileSearchStores/handbook-123?force=true", EMPTY)

        store_on("gemini", "fileSearchStores/handbook-123", context).remove(document_name).delete

        {document.count, request.count}.should eq({1, 1})
      end
    end

    it "raises when the provider does not confirm a delete" do
      StubServer.with("gemini") do |context, stubs|
        stubs.on("DELETE", "/v1beta/#{document_name}?force=true", status: 302)
        stubs.on("DELETE", "/v1beta/fileSearchStores/handbook-123?force=true", status: 302)
        store = store_on("gemini", "fileSearchStores/handbook-123", context)

        expect_raises(CrystalLLM::Error, "#{document_name} was not deleted (HTTP 302)") { store.remove(document_name) }
        expect_raises(CrystalLLM::Error, "fileSearchStores/handbook-123 was not deleted (HTTP 302)") { store.delete }
      end
    end
  end

  describe "on Mistral" do
    document_body = {id: "doc-1", library_id: "lib-1", name: "ruby.txt", size: 120, created_at: "2026-12-18T10:00:00Z",
                     process_status: "todo", processing_status: "Running", mime_type: "text/plain", extension: "txt"}
    documents = "/v1/libraries/lib-1/documents"

    it "creates a library" do
      StubServer.with("mistral") do |context, stubs|
        request = stubs.on("POST", "/v1/libraries", {id: "lib-1", name: "Handbook", nb_documents: 0, total_size: 0})

        VectorStore.create("Handbook", provider: :mistral, context: context).id.should eq("lib-1")
        request.body.should eq(j({name: "Handbook"}))
      end
    end

    it "uploads a document and sets its attributes" do
      StubServer.with("mistral") do |context, stubs|
        upload = stubs.on("POST", documents, document_body)
        patch = stubs.on("PATCH", "#{documents}/doc-1", document_body.merge(attributes: {team: "support"}))

        document = store_on("mistral", "lib-1", context).add(FIXTURE_PATH, attributes: {team: "support"})

        upload.requests.first.body.should match(/name="file"; filename="ruby.txt"/)
        patch.body.should eq(j({attributes: {team: "support"}}))
        document.id.should eq("doc-1")
        document.filename.should eq("ruby.txt")
        document.status.should eq("processing")
        document.attributes.should eq(json_hash(%({"team": "support"})))
      end
    end

    it "removes the new document when setting its attributes fails" do
      StubServer.with("mistral") do |context, stubs|
        stubs.on("POST", documents, document_body)
        stubs.on("PATCH", "#{documents}/doc-1", {message: "Invalid attributes"}, status: 422)
        cleanup = stubs.on("DELETE", "#{documents}/doc-1", status: 204)

        expect_raises(CrystalLLM::Error) do
          store_on("mistral", "lib-1", context).add(FIXTURE_PATH, attributes: {team: "support"})
        end
        cleanup.count.should eq(1)
      end
    end

    it "sends a path, an IO, and an IO that cannot rewind" do
      StubServer.with("mistral") do |context, stubs|
        upload = stubs.on("POST", documents, document_body)
        text = "Ruby is a programmer-friendly language."
        read = IO::Memory.new(text)
        read.gets_to_end
        store = store_on("mistral", "lib-1", context)

        store.add(CrystalLLM::Attachment.new(read, filename: "ruby.txt"))
        store.add(CrystalLLM::Attachment.new(OneWayIO.new(text), filename: "ruby.txt", mime_type: "text/plain"))
        store.add(FIXTURE_PATH)

        bodies = upload.requests.map(&.body)
        bodies[0].should contain(text)
        bodies[1].should contain("programmer-friendly")
        bodies[2].should contain(File.read(FIXTURE_PATH))
        bodies.each do |body|
          body.should contain(%(filename="ruby.txt"))
          body.should contain("Content-Type: text/plain")
        end
      end
    end

    it "downloads a URL attachment with the store configuration" do
      StubServer.with("mistral") do |context, stubs|
        download = stubs.on("GET", "/ruby.txt", "Ruby is a programmer-friendly language.", content_type: "text/plain")
        upload = stubs.on("POST", documents, document_body)
        log = IO::Memory.new
        context.config.logger = Log.new("spec", Log::IOBackend.new(log, dispatcher: Log::DispatchMode::Sync),
          Log::Severity::Debug)
        attachment = CrystalLLM::Attachment.new("#{stubs.base}/ruby.txt", mime_type: "text/plain")

        store_on("mistral", "lib-1", context).add(attachment)

        download.count.should eq(1)
        upload.requests.first.body.should contain("programmer-friendly")
        attachment.config.should be(CrystalLLM.config)
        log.to_s.should match(/GET \S+\/ruby\.txt/)
      end
    end

    it "deletes a library" do
      StubServer.with("mistral") do |context, stubs|
        library = stubs.on("DELETE", "/v1/libraries/lib-1", EMPTY)

        store_on("mistral", "lib-1", context).delete

        library.count.should eq(1)
      end
    end

    it "raises when the provider does not confirm a delete" do
      StubServer.with("mistral") do |context, stubs|
        stubs.on("DELETE", "#{documents}/doc-1", status: 302)
        stubs.on("DELETE", "/v1/libraries/lib-1", status: 302)
        store = store_on("mistral", "lib-1", context)

        expect_raises(CrystalLLM::Error, "libraries/lib-1/documents/doc-1 was not deleted (HTTP 302)") do
          store.remove("doc-1")
        end
        expect_raises(CrystalLLM::Error, "libraries/lib-1 was not deleted (HTTP 302)") { store.delete }
      end
    end

    it "uploads a document without attributes in one request" do
      StubServer.with("mistral") do |context, stubs|
        stubs.on("POST", documents, document_body)

        store_on("mistral", "lib-1", context).add(FIXTURE_PATH).id.should eq("doc-1")
        stubs.requests.size.should eq(1)
      end
    end

    it "pages through documents by number" do
      StubServer.with("mistral") do |context, stubs|
        stubs.on("GET", "#{documents}?page=0&page_size=100", {data: [document_body], pagination: {has_more: true}})
        stubs.on("GET", "#{documents}?page=1&page_size=100",
          {data: [document_body.merge(process_status: "done")], pagination: {has_more: false}})

        store_on("mistral", "lib-1", context).documents.map(&.status).should eq(%w[processing ready])
      end
    end

    it "lists libraries by page token" do
      StubServer.with("mistral") do |context, stubs|
        stubs.on("GET", "/v1/libraries?page_size=100", {data: [{id: "lib-1", name: "A"}], next_page_token: "next"})
        stubs.on("GET", "/v1/libraries?page_size=100&page_token=next", {data: [{id: "lib-2", name: "B"}]})

        VectorStore.all(provider: :mistral, context: context).map(&.name).should eq(%w[A B])
      end
    end
  end

  describe "on xAI" do
    collections = "/management/v1/collections"
    document_body = {file_metadata: {file_id: "file_1", name: "ruby.txt", size_bytes: "120",
                                     content_type: "text/plain", created_at: "2026-12-18T10:00:00Z"},
                     fields: {team: "support"}, status: "DOCUMENT_STATUS_PROCESSING"}

    it "creates a collection with the management key" do
      StubServer.with("xai") do |context, stubs|
        context.config.xai_management_api_key = "management-key"
        request = stubs.on("POST", collections,
          {collection_id: "collection_1", collection_name: "Handbook", documents_count: 0})

        store = VectorStore.create("Handbook", provider: :xai, context: context)

        store.id.should eq("collection_1")
        store.name.should eq("Handbook")
        store.document_count.should eq(0)
        request.body.should eq(j({collection_name: "Handbook"}))
        request.requests.first.headers.get("Authorization").should eq(["Bearer management-key"])
      end
    end

    it "requires a management key" do
      StubServer.with("xai") do |context|
        expect_raises(CrystalLLM::ConfigurationError, /xai_management_api_key/) do
          VectorStore.all(provider: :xai, context: context)
        end
      end
    end

    it "uploads a file and adds it to the collection with fields" do
      StubServer.with("xai") do |context, stubs|
        context.config.xai_management_api_key = "management-key"
        upload = stubs.on("POST", "/v1/files", {id: "file_1", filename: "ruby.txt", bytes: 120})
        add = stubs.on("POST", "#{collections}/collection_1/documents/file_1", EMPTY)
        stubs.on("GET", "#{collections}/collection_1/documents/file_1", document_body)

        document = store_on("xai", "collection_1", context).add(FIXTURE_PATH, attributes: {team: "support"})

        upload.requests.first.headers["Authorization"].should eq("Bearer test-key")
        add.body.should eq(j({fields: {team: "support"}}))
        document.id.should eq("file_1")
        document.filename.should eq("ruby.txt")
        document.byte_size.should eq(120)
        document.status.should eq("processing")
        document.attributes.should eq(json_hash(%({"team": "support"})))
      end
    end

    it "adds a file without fields and deletes it when adding fails" do
      StubServer.with("xai") do |context, stubs|
        context.config.xai_management_api_key = "management-key"
        stubs.on("POST", "/v1/files", {id: "file_1", filename: "ruby.txt"})
        add = stubs.on("POST", "#{collections}/collection_1/documents/file_1", {error: "collection not found"},
          status: 404)
        cleanup = stubs.on("DELETE", "/v1/files/file_1", {deleted: true})

        expect_raises(CrystalLLM::Error) { store_on("xai", "collection_1", context).add(FIXTURE_PATH) }
        add.body.should eq(j(EMPTY))
        cleanup.count.should eq(1)
      end
    end

    it "keeps the file once the collection accepted it" do
      StubServer.with("xai") do |context, stubs|
        context.config.xai_management_api_key = "management-key"
        stubs.on("POST", "/v1/files", {id: "file_1", filename: "ruby.txt"})
        stubs.on("POST", "#{collections}/collection_1/documents/file_1", EMPTY)
        stubs.on("GET", "#{collections}/collection_1/documents/file_1", {error: "unavailable"}, status: 503)

        expect_raises(CrystalLLM::Error) { store_on("xai", "collection_1", context).add(FIXTURE_PATH) }
        requested?(stubs, "DELETE", /files/).should be_false
      end
    end

    it "asks for the management key before uploading" do
      StubServer.with("xai") do |context, stubs|
        expect_raises(CrystalLLM::ConfigurationError) { store_on("xai", "collection_1", context).add(FIXTURE_PATH) }
        stubs.requests.should be_empty
      end
    end

    it "signs with the management key the configuration holds now" do
      StubServer.with("xai") do |context, stubs|
        context.config.xai_management_api_key = "management-key"
        provider = CrystalLLM::Providers::XAI.new(context.config)
        request = stubs.on("GET", "#{collections}/collection_1", {collection_id: "collection_1"})

        provider.find_vector_store("collection_1")
        context.config.xai_management_api_key = "rotated-key"
        provider.find_vector_store("collection_1")

        request.requests.map(&.headers["Authorization"]).should eq(["Bearer management-key", "Bearer rotated-key"])
      end
    end

    it "deletes nothing when the upload fails" do
      StubServer.with("xai") do |context, stubs|
        context.config.xai_management_api_key = "management-key"
        stubs.on("POST", "/v1/files", {error: "down"}, status: 500)

        expect_raises(CrystalLLM::ServerError) { store_on("xai", "collection_1", context).add(FIXTURE_PATH) }
        requested?(stubs, "DELETE", /files/).should be_false
      end
    end

    it "deletes the collection with its files" do
      StubServer.with("xai") do |context, stubs|
        context.config.xai_management_api_key = "management-key"
        stubs.on("GET", "#{collections}/collection_1/documents?limit=100", {documents: [document_body]})
        file = stubs.on("DELETE", "/v1/files/file_1", {deleted: true})
        collection = stubs.on("DELETE", "#{collections}/collection_1", EMPTY)

        store_on("xai", "collection_1", context).delete

        {file.count, collection.count}.should eq({1, 1})
      end
    end

    it "pages through documents by token" do
      StubServer.with("xai") do |context, stubs|
        context.config.xai_management_api_key = "management-key"
        path = "#{collections}/collection_1/documents?limit=100"
        stubs.on("GET", path, {documents: [document_body], pagination_token: "next"})
        stubs.on("GET", "#{path}&pagination_token=next",
          {documents: [document_body.merge(status: "DOCUMENT_STATUS_FAILED", error_message: "Could not parse")]})

        store_on("xai", "collection_1", context).documents.map { |document| {document.status, document.error} }
          .should eq([{"processing", nil}, {"failed", "Could not parse"}])
      end
    end

    it "removes a document and the file behind it" do
      StubServer.with("xai") do |context, stubs|
        context.config.xai_management_api_key = "management-key"
        detach = stubs.on("DELETE", "#{collections}/collection_1/documents/file_1", EMPTY)
        file = stubs.on("DELETE", "/v1/files/file_1", {deleted: true})

        store_on("xai", "collection_1", context).remove("file_1")

        {detach.count, file.count}.should eq({1, 1})
      end
    end
  end
end
