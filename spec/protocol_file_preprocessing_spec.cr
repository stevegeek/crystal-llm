# ported from spec/ruby_llm/protocol_file_preprocessing_spec.rb @ ruby_llm 2.3.0.

require "./spec_helper"
require "./support/fake_provider"

# Refers to uploaded files: an attachment of more than 4 bytes that is not
# an image is uploaded with the "user_data" purpose. Office documents are
# not supported at all.
private class ProtocolSpecUploadingChat < FakeLLM::Chat
  def supported_attachment?(attachment : CrystalLLM::Attachment) : Bool
    attachment.extension != "docx"
  end

  private def provider_file_references? : Bool
    true
  end

  private def default_large_file_upload_threshold : Float64
    4.0
  end

  private def provider_file_attachable?(attachment : CrystalLLM::Attachment) : Bool
    !attachment.image?
  end

  private def provider_file_upload_options(attachment : CrystalLLM::Attachment) : Payload
    json(purpose: "user_data")
  end
end

# Reads the expiry the upload server reports.
private class ProtocolSpecExpiringFiles < FakeLLM::Files
  private def parse_file(data : JSON::Any) : CrystalLLM::UploadedFile
    expires_at = data["expires_in"]?.try(&.as_i?).try { |seconds| Time.utc + seconds.seconds }
    CrystalLLM::UploadedFile.new(id: data["id"].as_s, provider: slug, filename: data["filename"]?.try(&.as_s?),
      purpose: data["purpose"]?.try(&.as_s?), expires_at: expires_at)
  end
end

# The fake provider again, for classes of this file to subclass: a subclass
# of FakeLLM::Provider itself would make that type virtual in every spec
# file compiled with this one.
private abstract class ProtocolSpecUploadBase < CrystalLLM::Provider
  def self.display_name : String
    "Fake"
  end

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

private class ProtocolSpecUploadProvider < ProtocolSpecUploadBase
  protocol :chat, ProtocolSpecUploadingChat
  protocol :files, ProtocolSpecExpiringFiles

  # How often a request asked which protocol to speak.
  getter resolutions = 0

  def protocol_for(model : CrystalLLM::Model?, request : Request) : CrystalLLM::Protocol.class
    @resolutions += 1
    super
  end
end

private class ProtocolSpecOtherUploadProvider < ProtocolSpecUploadBase
  protocol :chat, ProtocolSpecUploadingChat
  protocol :files, ProtocolSpecExpiringFiles
end

# Cannot name the account its files belong to.
private class ProtocolSpecAnonymousUploadProvider < ProtocolSpecUploadBase
  protocol :chat, ProtocolSpecUploadingChat
  protocol :files, ProtocolSpecExpiringFiles

  def account_identity : String?
    nil
  end
end

# Gemini, answering every upload with one file.
private class ProtocolSpecGeminiUploads < CrystalLLM::Providers::Gemini
  protocol :gemini, CrystalLLM::Protocols::Gemini
  protocol :files, CrystalLLM::Protocols::Gemini::Files

  def upload_file(file : CrystalLLM::Protocol::FileSource, *, filename : String? = nil, purpose : String? = nil,
                  expires_in : Int? = nil, uri : String? = nil, content_type : String? = nil,
                  provider_options : CrystalLLM::Protocol::Payload = CrystalLLM::Protocol::Payload.new) : CrystalLLM::UploadedFile
    CrystalLLM::UploadedFile.new(id: "files/sales", provider: "gemini", filename: "sales.xlsx",
      mime_type: CrystalLLM::Attachment.wrap(file).first.mime_type, uri: "https://example.test/files/sales")
  end
end

# Has no Files API.
private class ProtocolSpecFilelessProvider < ProtocolSpecUploadBase
  protocol :chat, ProtocolSpecUploadingChat
end

# A Files API: uploads get the next of `ids`, and a file can be found while
# it is in `existing`. `expires_in` gives the seconds a file has left. It also
# counts tokens, for the provider that asks.
private class ProtocolSpecFilesAPI
  property ids = [] of String
  property existing = Set(String).new
  property expires_in = {} of String => Int32
  getter uploads = [] of String
  getter finds = [] of String

  def handler : HTTP::Server::Context, Int32 ->
    ->(context : HTTP::Server::Context, _count : Int32) do
      request = context.request
      if request.method == "POST" && request.path == "/v1/files"
        id = ids.shift? || "file_#{uploads.size}"
        uploads << id
        existing << id
        reply(context, 200, file(id))
      elsif request.method == "GET" && (id = request.path.lchop?("/v1/files/"))
        finds << id
        existing.includes?(id) ? reply(context, 200, file(id)) : reply(context, 404, %({"error": {"message": "File not found"}}))
      elsif request.path == "/v1/count_tokens"
        reply(context, 200, %({"tokens": 7}))
      else
        reply(context, 400, %({"error": {"message": "Refused #{request.path}"}}))
      end
    end
  end

  private def file(id : String) : String
    {id: id, filename: "clip.mp4", expires_in: expires_in[id]?}.to_json
  end

  private def reply(context : HTTP::Server::Context, status : Int32, body : String) : Nil
    TransportSpec.json(context, status, body)
  end
end

private class ProtocolSpecFileStore < CrystalLLM::Attachment::ProviderFileStore
  getter files = {} of {String, String} => CrystalLLM::UploadedFile

  def fetch(*, provider : String, account : String) : CrystalLLM::UploadedFile?
    @files[{provider, account}]?
  end

  def store(upload : CrystalLLM::UploadedFile, *, provider : String, account : String) : Nil
    @files[{provider, account}] = upload
  end

  def forget(id : String, *, provider : String, account : String) : Nil
    @files.reject! { |key, upload| key == {provider, account} && upload.id == id }
  end
end

private def with_files_api(api = ProtocolSpecFilesAPI.new, & : String, ProtocolSpecFilesAPI, Array(TransportSpec::Request) ->) : Nil
  TransportSpec.with_server(api.handler) { |base, requests| yield "#{base}/v1", api, requests }
end

private def upload_provider(base : String) : ProtocolSpecUploadProvider
  ProtocolSpecUploadProvider.new(FakeLLM.config(base))
end

private def chat(provider : CrystalLLM::Provider) : ProtocolSpecUploadingChat
  ProtocolSpecUploadingChat.new(provider, FakeLLM.model)
end

# Yields a chat with the upload provider.
private def with_upload_chat(& : CrystalLLM::Chat, ProtocolSpecFilesAPI ->) : Nil
  with_files_api do |base, api, _requests|
    CrystalLLM::Provider.register(:fake, ProtocolSpecUploadProvider)
    CrystalLLM.config.fake_api_key = "fake-key"
    CrystalLLM.config.fake_api_base = base
    yield CrystalLLM.chat(model: "fake-1", provider: :fake, assume_model_exists: true), api
  end
end

private def video(content : String = "video bytes") : CrystalLLM::Attachment
  CrystalLLM::Attachment.new(IO::Memory.new(content), filename: "clip.mp4")
end

private def user(content : String, *attachments : CrystalLLM::Attachment) : CrystalLLM::Message
  CrystalLLM::Message.new(role: "user", content: content, attachments: attachments.to_a)
end

private def sent_file_id(protocol : CrystalLLM::Protocol, attachment : CrystalLLM::Attachment) : String?
  protocol.preprocess_message(user("Watch this", attachment)).attachments.first.provider_file_id
end

private def stored_file(id : String, expires_at : Time? = Time.utc + 48.hours) : CrystalLLM::UploadedFile
  CrystalLLM::UploadedFile.new(id: id, provider: "fake", filename: "clip.mp4", mime_type: "video/mp4",
    expires_at: expires_at)
end

private def not_found(message : String = "Not found", body : String = "") : CrystalLLM::Error
  CrystalLLM::Error.new(message, response: http_response(404, body))
end

describe CrystalLLM::Protocol do
  before_each do
    CrystalLLM::Provider.register(:fake, ProtocolSpecUploadProvider)
    CrystalLLM::Protocol::StoredUploads.files.clear
  end

  it "uploads a replacement only after the application converts the unsupported attachment" do
    with_files_api do |base, api, _requests|
      api.ids = ["files/converted"]
      document = CrystalLLM::Attachment.new(IO::Memory.new("office document"), filename: "report.docx")
      replacement = CrystalLLM::Attachment.new(IO::Memory.new("pdf bytes"), filename: "report.pdf")
      message = user("Read this.", document)
      converted = [] of CrystalLLM::Attachment
      handler = ->(attachment : CrystalLLM::Attachment) do
        converted << attachment
        replacement.as(CrystalLLM::Attachment?)
      end

      processed = chat(upload_provider(base)).preprocess_message(message, unsupported_attachment: handler)

      processed.attachments.first.provider_file_id.should eq("files/converted")
      api.uploads.should eq(["files/converted"])
      converted.size.should eq(1)
      converted.first.should be(document)
      message.attachments.size.should eq(1)
      message.attachments.first.should be(document)
    end
  end

  it "uploads oversized attachments and stores a provider-file attachment" do
    with_files_api do |base, api, _requests|
      api.ids = ["files/abc"]
      message = user("Watch this", video)

      processed = chat(upload_provider(base)).preprocess_message(message)

      processed.should_not be(message)
      processed.content.should eq("Watch this")
      processed.attachments.first.provider_file?.should be_true
      processed.attachments.first.provider_file_id.should eq("files/abc")
    end
  end

  it "sends a large Excel workbook to Gemini by file URI" do
    config = CrystalLLM::Configuration.new
    config.gemini_api_key = "test"
    provider = ProtocolSpecGeminiUploads.new(config)
    protocol = CrystalLLM::Protocols::Gemini.new(provider, CrystalLLM::Model.default("gemini-1", "gemini"))
    workbook = CrystalLLM::Attachment.new(IO::Memory.new("x" * (25 * 1024 * 1024)), filename: "sales.xlsx")

    processed = protocol.preprocess_message(
      CrystalLLM::Message.new(role: :user, content: "Compare sales", attachments: [workbook]))

    processed.attachments.first.provider_file_id.should eq("files/sales")
    parts = CrystalLLM::Protocols::Gemini::Media.render_content(processed.content, processed.attachments)
    JSON.parse(parts.to_json)[1].should eq(JSON.parse({file_data: {
      mime_type: workbook.mime_type, file_uri: "https://example.test/files/sales",
    }}.to_json))
  end

  it "leaves small Gemini attachments inline" do
    config = CrystalLLM::Configuration.new
    config.gemini_api_key = "test"
    protocol = CrystalLLM::Protocols::Gemini.new(ProtocolSpecGeminiUploads.new(config),
      CrystalLLM::Model.default("gemini-1", "gemini"))
    message = user("Watch this", video("x" * 1024))

    protocol.preprocess_message(message).should be(message)
  end

  {"PDFs" => "large.pdf", "documents beyond PDFs" => "large.docx"}.each do |kind, filename|
    it "uploads oversized Responses #{kind} with OpenAI's user_data purpose" do
      with_files_api do |base, api, requests|
        api.ids = ["file_123"]
        config = CrystalLLM::Configuration.new
        config.openai_api_key = "test"
        config.openai_api_base = base
        protocol = CrystalLLM::Protocols::Responses.new(CrystalLLM::Providers::OpenAI.new(config),
          CrystalLLM::Model.default("gpt-5.4", "openai"))
        attachment = CrystalLLM::Attachment.new(IO::Memory.new("x" * (51 * 1024 * 1024)), filename: filename)

        processed = protocol.preprocess_message(user("Summarize this", attachment))

        processed.attachments.first.provider_file_id.should eq("file_123")
        requests.size.should eq(1)
        requests.first.body.byte_slice(0, 1000).should match(/name="purpose"\r\n\r\nuser_data/)
      end
    end
  end

  it "leaves the upload size limit to the provider" do
    with_files_api do |base, api, _requests|
      api.ids = ["file_789"]
      config = CrystalLLM::Configuration.new
      config.openrouter_api_key = "test"
      config.openrouter_api_base = base
      protocol = CrystalLLM::Providers::OpenRouter::ChatCompletions.new(CrystalLLM::Providers::OpenRouter.new(config),
        CrystalLLM::Model.default("test-model", "openrouter"))
      attachment = CrystalLLM::Attachment.new(IO::Memory.new("x" * (101 * 1024 * 1024)), filename: "huge.pdf")

      protocol.preprocess_message(user("Summarize this", attachment)).attachments.first.provider_file_id
        .should eq("file_789")
    end
  end

  it "does not auto-upload Vertex AI Claude attachments as Anthropic file IDs" do
    config = CrystalLLM::Configuration.new
    config.vertexai_project_id = "test"
    config.vertexai_location = "global"
    config.vertexai_batch_gcs_uri = "gs://bucket/uploads"
    protocol = CrystalLLM::Providers::VertexAI::Anthropic.new(CrystalLLM::Providers::VertexAI.new(config),
      CrystalLLM::Model.default("claude-haiku-4-5", "vertexai"))
    attachment = CrystalLLM::Attachment.new(IO::Memory.new("x" * (30 * 1024 * 1024)), filename: "large.pdf")
    message = user("Summarize this", attachment)

    protocol.preprocess_message(message).should be(message)
  end

  describe "in a chat" do
    it "preprocesses at request time rather than when messages are added" do
      with_upload_chat do |chat, api|
        chat.add_message(user("Watch this", video))
        api.uploads.should be_empty

        chat.render
        api.uploads.size.should eq(1)
      end
    end

    it "preprocesses the messages it counts tokens for" do
      with_upload_chat do |chat, api|
        chat.add_message(user("Watch this", video))
        chat.count_tokens("And this").should eq(7)

        api.uploads.size.should eq(1)
      end
    end

    it "resolves the preprocessing protocol once per request" do
      with_upload_chat do |chat, _api|
        5.times { |index| chat.add_message(FakeLLM.user("message #{index}")) }
        provider = chat.provider.as(ProtocolSpecUploadProvider)
        before = provider.resolutions

        chat.render

        # Once to preprocess the messages, once to render the payload.
        (provider.resolutions - before).should eq(2)
      end
    end
  end

  it "uploads once per provider and keeps the original attachment in the message" do
    with_files_api do |base, api, _requests|
      attachment = video
      message = user("Watch this", attachment)
      protocol = chat(upload_provider(base))

      first = protocol.preprocess_message(message)
      second = protocol.preprocess_message(message)

      api.uploads.size.should eq(1)
      second.attachments.first.provider_file_id.should eq(first.attachments.first.provider_file_id)
      message.attachments.first.should be(attachment)
      attachment.provider_file?.should be_false
    end
  end

  it "replaces an upload past its retention window" do
    with_files_api do |base, api, _requests|
      api.ids = ["files/old", "files/new"]
      api.expires_in = {"files/old" => 30, "files/new" => 48 * 3600}
      message = user("Watch this", video)
      protocol = chat(upload_provider(base))

      protocol.preprocess_message(message).attachments.first.provider_file_id.should eq("files/old")
      protocol.preprocess_message(message).attachments.first.provider_file_id.should eq("files/new")
      api.uploads.size.should eq(2)
    end
  end

  it "uploads separately for each provider" do
    CrystalLLM::Provider.register(:other, ProtocolSpecOtherUploadProvider)
    with_files_api do |base, api, _requests|
      api.ids = ["files/abc", "file_123"]
      attachment = CrystalLLM::Attachment.new(IO::Memory.new("pdf bytes"), filename: "report.pdf")
      message = user("Summarize this", attachment)

      from_fake = chat(upload_provider(base)).preprocess_message(message)
      from_other = chat(ProtocolSpecOtherUploadProvider.new(FakeLLM.config(base))).preprocess_message(message)

      from_fake.attachments.first.provider_file_id.should eq("files/abc")
      from_other.attachments.first.provider_file_id.should eq("file_123")
      attachment.provider_uploads.values.map(&.id).sort!.should eq(["file_123", "files/abc"])
      attachment.provider_uploads.keys.map(&.split(':').first).sort!.should eq(%w[fake other])
    end
  end

  it "uploads again for the same provider under different credentials" do
    with_files_api do |base, api, _requests|
      other_config = FakeLLM.config(base)
      other_config.fake_api_key = "sk-other-tenant"
      tenants = [upload_provider(base), ProtocolSpecUploadProvider.new(other_config)]
      attachment = CrystalLLM::Attachment.new(IO::Memory.new("pdf bytes"), filename: "report.pdf")
      message = user("Summarize this", attachment)

      ids = tenants.map { |provider| chat(provider).preprocess_message(message).attachments.first.provider_file_id }

      ids.should eq(%w[file_0 file_1])
      api.uploads.size.should eq(2)
      attachment.provider_uploads.keys.join.should_not contain("sk-other-tenant")
    end
  end

  it "leaves small attachments inline" do
    with_files_api do |base, api, _requests|
      message = user("Watch this", video("tiny"))

      chat(upload_provider(base)).preprocess_message(message).should be(message)
      api.uploads.should be_empty
    end
  end

  it "uploads with the options the protocol names" do
    with_files_api do |base, _api, requests|
      sent_file_id(chat(upload_provider(base)), video).should eq("file_0")

      requests.first.resource.should eq("/v1/files")
      requests.first.body.should match(/name="purpose"\r\n\r\nuser_data/)
      requests.first.body.should contain(%(filename="clip.mp4"))
      requests.first.body.should contain("video bytes")
    end
  end

  it "leaves an attachment the protocol cannot refer to inline, whatever its size" do
    with_files_api do |base, api, _requests|
      image = CrystalLLM::Attachment.new(IO::Memory.new("png bytes"), filename: "photo.png")
      message = user("Look", image)

      chat(upload_provider(base)).preprocess_message(message).should be(message)
      api.uploads.should be_empty
    end
  end

  it "leaves an attachment that already is a provider file alone" do
    with_files_api do |base, api, _requests|
      message = user("Watch this", CrystalLLM::Attachment.new(stored_file("files/mine")))

      chat(upload_provider(base)).preprocess_message(message).should be(message)
      api.uploads.should be_empty
    end
  end

  it "uploads only the attachments that are large, and keeps the others as they are" do
    with_files_api do |base, _api, _requests|
      small = video("tiny")
      message = user("Watch these", small, video)

      processed = chat(upload_provider(base)).preprocess_message(message)

      processed.attachments.first.should be(small)
      processed.attachments.last.provider_file_id.should eq("file_0")
    end
  end

  it "keeps the resolution and the processing mode when it uploads" do
    with_files_api do |base, _api, _requests|
      document = CrystalLLM::Attachment.new(IO::Memory.new("pdf bytes"), filename: "a.pdf", resolution: :high)
      clip = CrystalLLM::Attachment.new(IO::Memory.new("mp4 bytes"), filename: "a.mp4", processing: :agentic)

      processed = chat(upload_provider(base)).preprocess_message(user("Read", document, clip))

      processed.attachments.map(&.provider_file_id).should eq(%w[file_0 file_1])
      processed.attachments.first.resolution.should eq("high")
      processed.attachments.last.processing.should eq("agentic")
    end
  end

  it "does not upload for a protocol that cannot refer to uploaded files" do
    with_files_api do |base, api, _requests|
      message = user("Watch this", video)

      FakeLLM::Chat.new(upload_provider(base), FakeLLM.model).preprocess_message(message).should be(message)
      api.uploads.should be_empty
    end
  end

  it "does not upload when the provider has no Files API" do
    with_files_api do |base, api, _requests|
      message = user("Watch this", video)

      chat(ProtocolSpecFilelessProvider.new(FakeLLM.config(base))).preprocess_message(message).should be(message)
      api.uploads.should be_empty
    end
  end

  it "does not upload when auto_upload_large_files is off" do
    with_files_api do |base, api, _requests|
      config = FakeLLM.config(base)
      config.auto_upload_large_files = false
      message = user("Watch this", video)

      chat(ProtocolSpecUploadProvider.new(config)).preprocess_message(message).should be(message)
      api.uploads.should be_empty
    end
  end

  it "uploads only what the user attached" do
    with_files_api do |base, api, _requests|
      message = CrystalLLM::Message.new(role: "assistant", content: "Here it is", attachments: [video])

      chat(upload_provider(base)).preprocess_message(message).should be(message)
      api.uploads.should be_empty
    end
  end

  describe "an attachment the protocol does not support" do
    it "stays when no handler is given, or the handler has no replacement" do
      with_files_api do |base, _api, _requests|
        document = CrystalLLM::Attachment.new(IO::Memory.new("doc"), filename: "report.docx")
        message = user("Read this.", document)
        handler = ->(_attachment : CrystalLLM::Attachment) { nil.as(CrystalLLM::Attachment?) }
        protocol = chat(upload_provider(base))

        protocol.preprocess_message(message).should be(message)
        protocol.preprocess_message(message, unsupported_attachment: handler).should be(message)
      end
    end

    it "is replaced without an upload when the replacement is small" do
      with_files_api do |base, api, _requests|
        document = CrystalLLM::Attachment.new(IO::Memory.new("doc"), filename: "report.docx")
        replacement = CrystalLLM::Attachment.new(IO::Memory.new("pdf"), filename: "report.pdf")
        handler = ->(_attachment : CrystalLLM::Attachment) { replacement.as(CrystalLLM::Attachment?) }

        processed = chat(upload_provider(base)).preprocess_message(user("Read this.", document),
          unsupported_attachment: handler)

        processed.attachments.size.should eq(1)
        processed.attachments.first.should be(replacement)
        api.uploads.should be_empty
      end
    end

    it "raises when the replacement is not supported either" do
      with_files_api do |base, _api, _requests|
        document = CrystalLLM::Attachment.new(IO::Memory.new("doc"), filename: "report.docx")
        handler = ->(_attachment : CrystalLLM::Attachment) do
          CrystalLLM::Attachment.new(IO::Memory.new("doc"), filename: "again.docx").as(CrystalLLM::Attachment?)
        end

        expect_raises(CrystalLLM::UnsupportedAttachmentError, /Unsupported attachment type: application\//) do
          chat(upload_provider(base)).preprocess_message(user("Read this.", document), unsupported_attachment: handler)
        end
      end
    end

    it "never asks the handler about an attachment the protocol supports" do
      with_files_api do |base, _api, _requests|
        asked = 0
        handler = ->(_attachment : CrystalLLM::Attachment) { asked += 1; nil.as(CrystalLLM::Attachment?) }
        message = user("Watch this", video("tiny"))

        chat(upload_provider(base)).preprocess_message(message, unsupported_attachment: handler).should be(message)
        asked.should eq(0)
      end
    end

    it "supports every attachment by default" do
      FakeLLM::Chat.new(ProtocolSpecUploadProvider.new(FakeLLM.config)).supported_attachment?(video).should be_true
    end
  end

  describe "with uploads stored for the attachment" do
    it "reuses a stored upload once the provider confirms it still has the file" do
      with_files_api do |base, api, _requests|
        provider = upload_provider(base)
        store = ProtocolSpecFileStore.new
        store.files[{"fake", provider.account_identity.not_nil!}] = stored_file("files/stored")
        api.existing << "files/stored"
        attachment = video
        attachment.provider_file_store = store

        sent_file_id(chat(provider), attachment).should eq("files/stored")
        api.uploads.should be_empty
        api.finds.should eq(["files/stored"])
      end
    end

    it "asks the provider about a stored upload once per process" do
      with_files_api do |base, api, _requests|
        provider = upload_provider(base)
        store = ProtocolSpecFileStore.new
        store.files[{"fake", provider.account_identity.not_nil!}] = stored_file("files/stored")
        api.existing << "files/stored"

        ids = Array.new(3) do
          attachment = video
          attachment.provider_file_store = store
          sent_file_id(chat(provider), attachment)
        end

        ids.should eq(["files/stored"] * 3)
        api.finds.size.should eq(1)
      end
    end

    it "uploads again and stores the new file when the provider no longer has the stored one" do
      with_files_api do |base, api, _requests|
        provider = upload_provider(base)
        store = ProtocolSpecFileStore.new
        store.files[{"fake", provider.account_identity.not_nil!}] = stored_file("files/gone")
        api.ids = ["files/new"]
        attachment = video
        attachment.provider_file_store = store
        sent = nil

        log = capture_log { sent = sent_file_id(chat(provider), attachment) }

        sent.should eq("files/new")
        store.files.values.map(&.id).should eq(["files/new"])
        log.should contain("Uploading again: fake could not find files/gone")
      end
    end

    it "uploads again without asking the provider when the stored file has expired" do
      with_files_api do |base, api, _requests|
        provider = upload_provider(base)
        store = ProtocolSpecFileStore.new
        store.files[{"fake", provider.account_identity.not_nil!}] = stored_file("files/old", Time.utc - 1.second)
        api.existing << "files/old"
        api.ids = ["files/new"]
        attachment = video
        attachment.provider_file_store = store

        sent_file_id(chat(provider), attachment).should eq("files/new")
        api.finds.should be_empty
      end
    end

    it "uploads again when the provider reports the stored file has expired" do
      with_files_api do |base, api, _requests|
        provider = upload_provider(base)
        store = ProtocolSpecFileStore.new
        store.files[{"fake", provider.account_identity.not_nil!}] = stored_file("files/old")
        api.existing << "files/old"
        api.expires_in["files/old"] = 0
        api.ids = ["files/new"]
        attachment = video
        attachment.provider_file_store = store

        sent_file_id(chat(provider), attachment).should eq("files/new")
        api.finds.should eq(["files/old"])
      end
    end

    it "stores a new upload and trusts it for the rest of the process" do
      with_files_api do |base, api, _requests|
        provider = upload_provider(base)
        store = ProtocolSpecFileStore.new
        api.ids = ["files/new"]

        sent = Array.new(2) do
          attachment = video
          attachment.provider_file_store = store
          sent_file_id(chat(provider), attachment)
        end

        sent.should eq(%w[files/new files/new])
        api.uploads.size.should eq(1)
        api.finds.should be_empty
      end
    end

    it "keeps each account apart" do
      with_files_api do |base, api, _requests|
        provider = upload_provider(base)
        other_config = FakeLLM.config(base)
        other_config.fake_api_key = "other-tenant"
        other = ProtocolSpecUploadProvider.new(other_config)
        store = ProtocolSpecFileStore.new
        store.files[{"fake", provider.account_identity.not_nil!}] = stored_file("files/ours")
        api.existing << "files/ours"
        api.ids = ["files/theirs"]
        attachment = video
        attachment.provider_file_store = store

        sent_file_id(chat(other), attachment).should eq("files/theirs")
        store.files.keys.sort!.should eq(
          [{"fake", provider.account_identity.not_nil!}, {"fake", other.account_identity.not_nil!}].sort!)
      end
    end

    it "keeps uploads in memory when the provider cannot name the account" do
      CrystalLLM::Provider.register(:fake, ProtocolSpecAnonymousUploadProvider)
      with_files_api do |base, api, _requests|
        api.ids = ["files/new"]
        store = ProtocolSpecFileStore.new
        attachment = video
        attachment.provider_file_store = store

        sent_file_id(chat(ProtocolSpecAnonymousUploadProvider.new(FakeLLM.config(base))), attachment)
          .should eq("files/new")
        store.files.should be_empty
      end
    end
  end

  describe "#discard_missing_uploads" do
    it "forgets the upload a failed request names, so the next request uploads again" do
      with_files_api do |base, api, _requests|
        protocol = chat(upload_provider(base))
        first = video
        second = video("other video")
        messages = [user("Watch these", first, second)]
        protocol.preprocess_message(messages.first)
        error = CrystalLLM::BadRequestError.new("file_1 was deleted", response: http_response(400))

        protocol.discard_missing_uploads(messages, error).map(&.id).should eq(["file_1"])

        first.provider_uploads.values.map(&.id).should eq(["file_0"])
        second.provider_uploads.should be_empty
        protocol.preprocess_message(messages.first).attachments.map(&.provider_file_id).should eq(%w[file_0 file_2])
        api.uploads.size.should eq(3)
      end
    end

    it "reads the file's name out of the response body" do
      with_files_api do |base, _api, _requests|
        protocol = chat(upload_provider(base))
        messages = [user("Watch this", video)]
        protocol.preprocess_message(messages.first)
        named = CrystalLLM::BadRequestError.new("Invalid request",
          response: http_response(400, %({"error": {"message": "No such file: file_0"}})))

        protocol.discard_missing_uploads(messages, named).map(&.id).should eq(["file_0"])
      end
    end

    it "forgets every upload when a 404 names none" do
      with_files_api do |base, _api, _requests|
        protocol = chat(upload_provider(base))
        first = video
        second = video("other video")
        messages = [user("Watch", first), user("And this", second, first)]
        messages.each { |message| protocol.preprocess_message(message) }

        protocol.discard_missing_uploads(messages, not_found).map(&.id).should eq(%w[file_0 file_1])
        first.provider_uploads.should be_empty
        second.provider_uploads.should be_empty
      end
    end

    it "forgets nothing for an error that names no upload and is not a 404" do
      with_files_api do |base, _api, _requests|
        protocol = chat(upload_provider(base))
        attachment = video
        messages = [user("Watch", attachment)]
        protocol.preprocess_message(messages.first)

        protocol.discard_missing_uploads(messages,
          CrystalLLM::BadRequestError.new("Invalid request", response: http_response(400))).should be_empty
        protocol.discard_missing_uploads(messages, CrystalLLM::Error.new("Invalid request")).should be_empty
        attachment.provider_uploads.size.should eq(1)
      end
    end

    it "leaves the uploads of another account alone" do
      with_files_api do |base, _api, _requests|
        attachment = video
        messages = [user("Watch", attachment)]
        chat(upload_provider(base)).preprocess_message(messages.first)
        other_config = FakeLLM.config(base)
        other_config.fake_api_key = "other-tenant"

        chat(ProtocolSpecUploadProvider.new(other_config)).discard_missing_uploads(messages, not_found)
          .should be_empty
        attachment.provider_uploads.size.should eq(1)
      end
    end

    it "forgets the stored file too, so another process uploads again" do
      with_files_api do |base, api, _requests|
        provider = upload_provider(base)
        store = ProtocolSpecFileStore.new
        attachment = video
        attachment.provider_file_store = store
        messages = [user("Watch", attachment)]
        protocol = chat(provider)
        protocol.preprocess_message(messages.first)
        store.files.values.map(&.id).should eq(["file_0"])

        protocol.discard_missing_uploads(messages, not_found).map(&.id).should eq(["file_0"])

        store.files.should be_empty
        sent_file_id(protocol, attachment).should eq("file_1")
        api.finds.should be_empty
      end
    end
  end
end
