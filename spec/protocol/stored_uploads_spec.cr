# Crystal-only: Protocol::StoredUploads.

require "../spec_helper"
require "../support/fake_provider"

private class ProtocolSpecStoredUploadsStore < CrystalLLM::Attachment::ProviderFileStore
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
    @files.delete({provider, account})
  end
end

# Cannot name the account its files belong to. It is not a subclass of
# FakeLLM::Provider, which would make that type virtual in every spec file
# compiled with this one.
private class ProtocolSpecStoredUploadsAnonymous < CrystalLLM::Provider
  protocol :chat, FakeLLM::Chat
  protocol :files, FakeLLM::Files

  def self.display_name : String
    "Fake"
  end

  def api_base : String
    "http://127.0.0.1:9/v1"
  end

  def headers : Hash(String, String)
    {} of String => String
  end
end

private def file(id : String, expires_at : Time? = nil) : CrystalLLM::UploadedFile
  CrystalLLM::UploadedFile.new(id: id, provider: "fake", filename: "clip.mp4", expires_at: expires_at)
end

private alias StoredUploads = CrystalLLM::Protocol::StoredUploads

# ruby_llm 2.3.0 specifies Protocol::StoredUploads through
# protocol_file_preprocessing_spec.rb; these follow
# lib/ruby_llm/protocol/stored_uploads.rb directly.
describe CrystalLLM::Protocol::StoredUploads do
  before_each do
    FakeLLM.register
    StoredUploads.files.clear
  end

  describe "#fetch" do
    it "uploads every time when the attachment has no store" do
      provider = FakeLLM::Provider.new(FakeLLM.config)
      uploads = StoredUploads.new(provider, nil)
      calls = 0

      2.times { uploads.fetch { calls += 1; file("file_#{calls}") }.id.should eq("file_#{calls}") }
      calls.should eq(2)
    end

    it "uploads every time when the provider cannot name the account" do
      CrystalLLM::Provider.register(:fake, ProtocolSpecStoredUploadsAnonymous)
      store = ProtocolSpecStoredUploadsStore.new
      uploads = StoredUploads.new(ProtocolSpecStoredUploadsAnonymous.new(FakeLLM.config), store)

      uploads.fetch { file("file_1") }.id.should eq("file_1")
      store.files.should be_empty
    end

    it "stores what it uploaded under the provider and the account, and remembers it for the process" do
      FakeLLM.with_server(FakeLLM.error(404, "File not found")) do |provider, requests|
        account = provider.account_identity.not_nil!
        store = ProtocolSpecStoredUploadsStore.new

        StoredUploads.new(provider, store).fetch { file("file_1") }.id.should eq("file_1")
        store.files.keys.should eq([{"fake", account}])
        StoredUploads.new(provider, store).fetch { file("file_2") }.id.should eq("file_1")
        requests.should be_empty
        StoredUploads.files.fetch({"fake", account, "file_1"}) { file("other") }.id.should eq("file_1")
      end
    end

    it "reuses a stored file the provider confirms, asking once" do
      FakeLLM.with_server(FakeLLM.json({id: "file_1", filename: "clip.mp4"})) do |provider, requests|
        store = ProtocolSpecStoredUploadsStore.new
        store.store(file("file_1"), provider: "fake", account: provider.account_identity.not_nil!)

        2.times { StoredUploads.new(provider, store).fetch { file("file_2") }.id.should eq("file_1") }
        requests.map(&.resource).should eq(["/v1/files/file_1"])
      end
    end

    it "uploads again when the provider no longer has the stored file" do
      FakeLLM.with_server(FakeLLM.error(404, "File not found")) do |provider, requests|
        account = provider.account_identity.not_nil!
        store = ProtocolSpecStoredUploadsStore.new
        store.store(file("file_1"), provider: "fake", account: account)
        fetched = nil

        log = capture_log { fetched = StoredUploads.new(provider, store).fetch { file("file_2") } }

        fetched.not_nil!.id.should eq("file_2")
        store.files[{"fake", account}].id.should eq("file_2")
        requests.size.should eq(1)
        log.should contain("Uploading again: fake could not find file_1 (File not found)")
      end
    end

    it "uploads again without asking when the stored file has expired" do
      FakeLLM.with_server(FakeLLM.json({id: "file_1"})) do |provider, requests|
        store = ProtocolSpecStoredUploadsStore.new
        store.store(file("file_1", Time.utc + 30.seconds), provider: "fake", account: provider.account_identity.not_nil!)

        StoredUploads.new(provider, store).fetch { file("file_2") }.id.should eq("file_2")
        requests.should be_empty
      end
    end
  end

  describe "#forget" do
    it "forgets the file in the store and in the process" do
      FakeLLM.with_server(FakeLLM.error(404, "File not found")) do |provider, _requests|
        account = provider.account_identity.not_nil!
        store = ProtocolSpecStoredUploadsStore.new
        uploads = StoredUploads.new(provider, store)
        upload = uploads.fetch { file("file_1") }

        uploads.forget(upload).should be_nil

        store.forgotten.should eq([{"file_1", "fake", account}])
        StoredUploads.files.fetch({"fake", account, "file_1"}) { file("fresh") }.id.should eq("fresh")
        uploads.fetch { file("file_2") }.id.should eq("file_2")
      end
    end

    it "does nothing without a store" do
      StoredUploads.new(FakeLLM::Provider.new(FakeLLM.config), nil).forget(file("file_1")).should be_nil
    end
  end

  it "shares one cache of confirmed files" do
    StoredUploads.files.should be(StoredUploads::FILES)
  end
end
