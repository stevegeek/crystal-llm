# ported from spec/ruby_llm/chat_provider_uploads_spec.rb @ ruby_llm 2.3.0
# Upstream chats on Anthropic, with its inline request limit lowered to 16
# bytes so the notes are uploaded, and compacts on xAI. Here a fake provider
# plays both parts against a local server: it uploads any file over 16 bytes
# to its Files API, refers to an uploaded file by its id (so a request that
# sends `file_old` holds `"file_old"`), cannot send an Office document, and
# compacts on `POST compact`. A missing file is a 404 (or a 400) whose error
# names it, as Anthropic's are.
# Not ported: nothing.

require "./spec_helper"
require "./support/chat_helpers"

module ChatProviderUploadsSpec
  # The fake wire format, uploading large files and refusing Office
  # documents, with a compaction endpoint.
  class UploadingChat < FakeLLM::Chat
    def supported_attachment?(attachment : CrystalLLM::Attachment) : Bool
      attachment.extension != "docx"
    end

    def render_compaction_payload(messages : Array(CrystalLLM::Message)) : Payload
      json(model: request_model.id, messages: messages.map { |message| render_message(message) })
    end

    def manual_compaction?(compaction : Payload) : Bool
      true
    end

    def compaction_url : String
      "compact"
    end

    def parse_compaction_response(response : CrystalLLM::Transport::Response) : CrystalLLM::Message
      usage = response.body["usage"]?
      CrystalLLM::Message.new(role: :assistant, content: response.body["summary"]?.try(&.as_s?),
        model: request_model.id, input_tokens: usage.try(&.["input"]?).try(&.as_i64?),
        output_tokens: usage.try(&.["output"]?).try(&.as_i64?), raw: response)
    end

    private def provider_file_references? : Bool
      true
    end

    private def default_large_file_upload_threshold : Float64
      16.0
    end

    private def provider_file_attachable?(attachment : CrystalLLM::Attachment) : Bool
      true
    end
  end

  # The fake Files API, which also deletes files.
  class DeletingFiles < FakeLLM::Files
    def delete(file_id : String) : CrystalLLM::Transport::Response?
      @connection.delete("files/#{file_id}")
    end
  end

  class Uploads < CrystalLLM::Provider
    protocol :chat, UploadingChat
    protocol :files, DeletingFiles

    def self.configuration_options : Array(String)
      %w[fake_api_key fake_api_base]
    end

    def self.configuration_requirements : Array(String)
      %w[fake_api_key]
    end

    def api_base : String
      configured_api_base("fake_api_base", "http://127.0.0.1:9/v1", endpoints: /\/chat\z/)
    end

    def headers : Hash(String, String)
      {"Authorization" => "Bearer #{@config.fake_api_key}"}
    end

    def account_identity : String?
      account_digest(api_base, @config.fake_api_key)
    end
  end

  # Remembers one upload per provider and account, and the uploads it was
  # told to forget.
  class Store < CrystalLLM::Attachment::ProviderFileStore
    getter files = {} of {String, String} => CrystalLLM::UploadedFile
    getter forgotten = [] of {String, String, String}

    def fetch(*, provider : String, account : String) : CrystalLLM::UploadedFile?
      @files[{provider, account}]?
    end

    def store(upload : CrystalLLM::UploadedFile, *, provider : String, account : String) : Nil
      @files[{provider, account}] = upload
    end

    def forget(id : String, *, provider : String, account : String) : Nil
      @forgotten << {id, provider, account}
      @files.delete({provider, account}) if @files[{provider, account}]?.try(&.id) == id
    end
  end

  # The provider's server: its Files API hands out `ids` in order and finds
  # `file_old`, and its chat and compaction endpoints answer with `replies`
  # and `compactions` in order.
  class Server
    property ids = [] of String
    property replies = [] of FakeLLM::Reply
    property compactions = [] of FakeLLM::Reply
    getter uploads = [] of String
    getter deleted = [] of String

    def handler : HTTP::Server::Context, Int32 -> Nil
      ->(context : HTTP::Server::Context, _count : Int32) do
        request = context.request
        path = request.path
        if request.method == "POST" && path == "/v1/files"
          id = ids.shift? || "file_#{uploads.size}"
          uploads << id
          TransportSpec.json(context, 200, file(id))
        elsif request.method == "GET" && (id = path.lchop?("/v1/files/"))
          if id == "file_old" && !deleted.includes?(id)
            TransportSpec.json(context, 200, file(id))
          else
            TransportSpec.json(context, 404, %({"error": {"message": "File not found: #{id}"}}))
          end
        elsif request.method == "DELETE" && (id = path.lchop?("/v1/files/"))
          deleted << id
          TransportSpec.json(context, 200, %({"id": "#{id}", "deleted": true}))
        elsif path == "/v1/chat"
          answer(context, replies.shift? || raise "No chat reply left")
        elsif path == "/v1/compact"
          answer(context, compactions.shift? || raise "No compaction reply left")
        else
          TransportSpec.json(context, 400, %({"error": {"message": "Refused #{path}"}}))
        end
        nil
      end
    end

    private def file(id : String) : String
      {id: id, filename: "notes.txt", bytes: 36}.to_json
    end

    private def answer(context : HTTP::Server::Context, reply : FakeLLM::Reply) : Nil
      context.response.status_code = reply.status
      context.response.content_type = reply.content_type
      context.response.print(reply.body)
    end
  end

  # What a spec example works with: the server, the requests it received,
  # the store, and the account the provider's files belong to.
  record Setup, server : Server, requests : Array(TransportSpec::Request), store : Store, account : String do
    def chat : CrystalLLM::Chat
      CrystalLLM.chat(model: "uploads-1", provider: :uploads, assume_model_exists: true)
    end

    def notes : CrystalLLM::Attachment
      attachment = CrystalLLM::Attachment.new(IO::Memory.new("Meeting notes long enough to upload."),
        filename: "notes.txt")
      attachment.provider_file_store = store
      attachment
    end

    def chat_requests : Array(TransportSpec::Request)
      requests.select { |request| request.resource.ends_with?("/chat") }
    end

    def compact_requests : Array(TransportSpec::Request)
      requests.select { |request| request.resource.ends_with?("/compact") }
    end

    # How many chat requests sent the file *id*.
    def sent_file(id : String) : Int32
      chat_requests.count(&.body.includes?(%("#{id}")))
    end

    def stored_ids : Array(String)
      store.files.values.map(&.id)
    end

    def confirmed?(id : String) : Bool
      key = {"uploads", account, id}
      confirmed = true
      CrystalLLM::Protocol::StoredUploads.files.fetch(key) do
        confirmed = false
        CrystalLLM::UploadedFile.new(id: id)
      end
      CrystalLLM::Protocol::StoredUploads.files.delete(key) unless confirmed
      confirmed
    end

    # A chat whose unsupported attachments become the notes, the
    # document it cannot send, and the attachments it was asked to
    # convert.
    def converted_chat : {CrystalLLM::Chat, CrystalLLM::Attachment, Array(CrystalLLM::Attachment)}
      document = CrystalLLM::Attachment.new(IO::Memory.new("Office document"), filename: "report.docx")
      replacement = notes
      chat = self.chat
      converted = [] of CrystalLLM::Attachment
      chat.convert_unsupported_attachments do |attachment|
        converted << attachment
        replacement.as(CrystalLLM::Attachment?)
      end
      {chat, document, converted}
    end
  end

  def self.with_setup(& : Setup ->) : Nil
    server = Server.new
    TransportSpec.with_server(server.handler) do |base, requests|
      ChatSpec.configure("#{base}/v1")
      CrystalLLM::Provider.register(:uploads, Uploads)
      account = Uploads.new(CrystalLLM.config).account_identity.not_nil!
      store = Store.new
      store.files[{"uploads", account}] = CrystalLLM::UploadedFile.new(id: "file_old", provider: "uploads")
      yield Setup.new(server, requests, store, account)
    end
  end

  def self.reply : FakeLLM::Reply
    FakeLLM.message("Noted.", input: 9, output: 2, model: "uploads-1")
  end

  def self.streamed(*texts : String) : FakeLLM::Reply
    FakeLLM.chunks(*texts, input: 9, output: 2, model: "uploads-1")
  end

  def self.streamed_error(text : String, message : String) : FakeLLM::Reply
    FakeLLM.stream({model: "uploads-1", content: text}, {error: {message: message, status: 404}})
  end

  def self.missing(id : String, status : Int32 = 404) : FakeLLM::Reply
    FakeLLM.error(status, "File not found: #{id}")
  end

  def self.compaction : FakeLLM::Reply
    FakeLLM.json({summary: "Compacted.", usage: {input: 23, output: 7}})
  end
end

describe CrystalLLM::Chat do
  it "uploads a file the provider deleted again and retries the request once" do
    ChatProviderUploadsSpec.with_setup do |setup|
      setup.server.ids = ["file_new"]
      setup.server.replies = [ChatProviderUploadsSpec.missing("file_old"), ChatProviderUploadsSpec.reply]

      response = setup.chat.ask("Summarize these notes", with: setup.notes)

      response.content.should eq("Noted.")
      setup.server.uploads.should eq(["file_new"])
      setup.sent_file("file_old").should eq(1)
      setup.sent_file("file_new").should eq(1)
      setup.stored_ids.should eq(["file_new"])
      setup.confirmed?("file_old").should be_false
    end
  end

  it "retries a streamed request that failed before streaming anything" do
    ChatProviderUploadsSpec.with_setup do |setup|
      setup.server.ids = ["file_new"]
      setup.server.replies = [ChatProviderUploadsSpec.missing("file_old", status: 400),
                              ChatProviderUploadsSpec.streamed("Noted.")]
      chunks = [] of String

      response = setup.chat.ask("Summarize these notes", with: setup.notes) do |chunk|
        chunk.content.try { |content| chunks << content }
      end

      response.content.should eq("Noted.")
      chunks.join.should eq("Noted.")
      setup.sent_file("file_new").should eq(1)
    end
  end

  it "never retries once streamed content reached the caller" do
    ChatProviderUploadsSpec.with_setup do |setup|
      setup.server.ids = ["file_new"]
      setup.server.replies = [ChatProviderUploadsSpec.streamed_error("Partial", "File not found: file_old")]
      chunks = [] of String?

      expect_raises(CrystalLLM::Error, /file_old/) do
        setup.chat.ask("Summarize these notes", with: setup.notes) { |chunk| chunks << chunk.content }
      end
      chunks.compact.join.should eq("Partial")
      setup.server.uploads.should be_empty
      setup.chat_requests.size.should eq(1)
    end
  end

  it "uploads again after a 404 that names no file" do
    ChatProviderUploadsSpec.with_setup do |setup|
      setup.server.ids = ["file_new"]
      setup.server.replies = [FakeLLM.error(404, "Not found"), ChatProviderUploadsSpec.reply]

      setup.chat.ask("Summarize these notes", with: setup.notes).content.should eq("Noted.")
      setup.sent_file("file_new").should eq(1)
    end
  end

  it "retries only once" do
    ChatProviderUploadsSpec.with_setup do |setup|
      setup.server.ids = ["file_new"]
      setup.server.replies = [ChatProviderUploadsSpec.missing("file_old"), ChatProviderUploadsSpec.missing("file_new")]

      expect_raises(CrystalLLM::Error, /file_new/) do
        setup.chat.ask("Summarize these notes", with: setup.notes)
      end
      setup.server.uploads.size.should eq(1)
      setup.chat_requests.size.should eq(2)
    end
  end

  it "does not retry errors about something else" do
    ChatProviderUploadsSpec.with_setup do |setup|
      setup.server.replies = [FakeLLM.error(400, "max_tokens is too large")]

      expect_raises(CrystalLLM::BadRequestError) do
        setup.chat.ask("Summarize these notes", with: setup.notes)
      end
      setup.server.uploads.should be_empty
      setup.chat_requests.size.should eq(1)
    end
  end

  it "uploads again on the next turn after the application deleted the file" do
    ChatProviderUploadsSpec.with_setup do |setup|
      setup.server.ids = ["file_new"]
      setup.server.replies = [ChatProviderUploadsSpec.reply, ChatProviderUploadsSpec.reply]
      chat = setup.chat
      chat.ask("Summarize these notes", with: setup.notes)

      CrystalLLM::UploadedFile.delete("file_old", provider: :uploads)
      chat.ask("Continue")

      setup.server.deleted.should eq(["file_old"])
      setup.server.uploads.should eq(["file_new"])
      setup.sent_file("file_old").should eq(1)
      setup.sent_file("file_new").should eq(1)
    end
  end

  it "does not retry a file the application uploaded itself" do
    ChatProviderUploadsSpec.with_setup do |setup|
      file = CrystalLLM::UploadedFile.new(id: "file_app", provider: "uploads", filename: "notes.txt",
        mime_type: "text/plain")
      setup.server.replies = [ChatProviderUploadsSpec.missing("file_app")]

      expect_raises(CrystalLLM::Error, /file_app/) do
        setup.chat.ask("Summarize these notes", with: file)
      end
      setup.chat_requests.size.should eq(1)
    end
  end

  describe "converted attachments" do
    it "reuses the conversion when an upload disappears after a successful turn" do
      ChatProviderUploadsSpec.with_setup do |setup|
        chat, document, converted = setup.converted_chat
        setup.server.ids = ["file_new"]
        setup.server.replies = [ChatProviderUploadsSpec.reply, ChatProviderUploadsSpec.missing("file_old"),
                                ChatProviderUploadsSpec.reply]

        chat.ask("Read this report", with: document).content.should eq("Noted.")
        chat.ask("Continue").content.should eq("Noted.")

        setup.server.uploads.size.should eq(1)
        setup.sent_file("file_old").should eq(2)
        setup.sent_file("file_new").should eq(1)
        converted.should eq([document])
        chat.messages.first.attachments.should eq([document])
        setup.stored_ids.should eq(["file_new"])
        setup.confirmed?("file_old").should be_false
      end
    end

    it "reuploads before any streamed content reaches the caller" do
      ChatProviderUploadsSpec.with_setup do |setup|
        chat, document, converted = setup.converted_chat
        setup.server.ids = ["file_new"]
        setup.server.replies = [ChatProviderUploadsSpec.missing("file_old", status: 400),
                                ChatProviderUploadsSpec.streamed("Noted.")]
        chunks = [] of String

        response = chat.ask("Read this report", with: document) do |chunk|
          chunk.content.try { |content| chunks << content }
        end

        response.content.should eq("Noted.")
        chunks.join.should eq("Noted.")
        setup.server.uploads.size.should eq(1)
        converted.should eq([document])
        chat.messages.first.attachments.should eq([document])
      end
    end

    it "reuploads after a 404 that names no file" do
      ChatProviderUploadsSpec.with_setup do |setup|
        chat, document, converted = setup.converted_chat
        setup.server.ids = ["file_new"]
        setup.server.replies = [FakeLLM.error(404, "Not found"), ChatProviderUploadsSpec.reply]

        chat.ask("Read this report", with: document).content.should eq("Noted.")
        setup.sent_file("file_new").should eq(1)
        converted.should eq([document])
      end
    end

    it "retries a missing converted upload only once" do
      ChatProviderUploadsSpec.with_setup do |setup|
        chat, document, converted = setup.converted_chat
        setup.server.ids = ["file_new"]
        setup.server.replies = [ChatProviderUploadsSpec.missing("file_old"),
                                ChatProviderUploadsSpec.missing("file_new")]

        expect_raises(CrystalLLM::Error, /file_new/) { chat.ask("Read this report", with: document) }
        setup.server.uploads.size.should eq(1)
        setup.chat_requests.size.should eq(2)
        converted.should eq([document])
      end
    end

    it "never retries a converted upload once streaming started" do
      ChatProviderUploadsSpec.with_setup do |setup|
        chat, document, _converted = setup.converted_chat
        setup.server.replies = [ChatProviderUploadsSpec.streamed_error("Partial", "File not found: file_old")]
        chunks = [] of String?

        expect_raises(CrystalLLM::Error, /file_old/) do
          chat.ask("Read this report", with: document) { |chunk| chunks << chunk.content }
        end
        chunks.compact.join.should eq("Partial")
        setup.server.uploads.should be_empty
        setup.chat_requests.size.should eq(1)
        setup.stored_ids.should eq(["file_old"])
      end
    end

    it "can replace a missing upload again on a later turn" do
      ChatProviderUploadsSpec.with_setup do |setup|
        chat, document, converted = setup.converted_chat
        setup.server.ids = ["file_new", "file_next"]
        setup.server.replies = [ChatProviderUploadsSpec.missing("file_old"), ChatProviderUploadsSpec.reply,
                                ChatProviderUploadsSpec.missing("file_new"), ChatProviderUploadsSpec.reply]

        chat.ask("Read this report", with: document).content.should eq("Noted.")
        chat.ask("Continue").content.should eq("Noted.")
        setup.server.uploads.size.should eq(2)
        converted.should eq([document])
        setup.stored_ids.should eq(["file_next"])
      end
    end

    it "preserves an unrelated upload on an original attachment" do
      ChatProviderUploadsSpec.with_setup do |setup|
        chat, document, converted = setup.converted_chat
        original = CrystalLLM::Attachment.new(IO::Memory.new("Other notes long enough to upload."),
          filename: "other.txt")
        setup.server.ids = ["file_other", "file_new"]
        setup.server.replies = [ChatProviderUploadsSpec.missing("file_old"), ChatProviderUploadsSpec.reply]

        chat.ask("Read these reports", with: [original, document]).content.should eq("Noted.")
        setup.server.uploads.size.should eq(2)
        setup.sent_file("file_other").should eq(2)
        original.provider_uploads.values.map(&.id).should eq(["file_other"])
        chat.messages.first.attachments.should eq([original, document])
        converted.should eq([document])
      end
    end

    it "forgets a shared replacement only once across transcript messages" do
      ChatProviderUploadsSpec.with_setup do |setup|
        chat, document, converted = setup.converted_chat
        other = CrystalLLM::Attachment.new(IO::Memory.new("Other Office document"), filename: "other.docx")
        setup.server.ids = ["file_new"]
        setup.server.replies = [ChatProviderUploadsSpec.reply, ChatProviderUploadsSpec.missing("file_old"),
                                ChatProviderUploadsSpec.reply]

        chat.ask("Read this report", with: document).content.should eq("Noted.")
        chat.ask("Read another report", with: other).content.should eq("Noted.")
        setup.store.forgotten.count({"file_old", "uploads", setup.account}).should eq(1)
        converted.should eq([document, other])
        chat.messages.select(&.role.==("user")).map(&.attachments).should eq([[document], [other]])
      end
    end
  end

  describe "compaction" do
    it "uploads a file the provider deleted again and compacts once more" do
      ChatProviderUploadsSpec.with_setup do |setup|
        setup.server.ids = ["file_new"]
        setup.server.compactions = [ChatProviderUploadsSpec.missing("file_old"), ChatProviderUploadsSpec.compaction]
        report = CrystalLLM::Attachment.new(IO::Memory.new("%PDF-1.4 long enough to upload"), filename: "report.pdf")
        report.provider_file_store = setup.store
        chat = setup.chat
        chat.add_message(role: :user, content: "Remember this report.", attachments: [report])

        chat.compact

        setup.compact_requests.count(&.body.includes?(%("file_new"))).should eq(1)
      end
    end
  end
end
