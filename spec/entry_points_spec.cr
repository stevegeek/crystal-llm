# Crystal-only: the module-level entry points that no other spec calls.

require "./spec_helper"
require "./support/fake_operations"

# The module-level entry points are one-line delegations; the specs of
# their subjects call most of them. These are the rest.
describe CrystalLLM do
  describe ".upload and .download" do
    it "uploads a file to a provider and downloads it again" do
      replies = [FakeLLM.json({id: "file_1", filename: "notes.txt", bytes: 5, purpose: "assistants"}),
                 FakeLLM::Reply.new(body: "hello", content_type: "application/octet-stream")]
      FakeOps.with_server(replies) do |requests|
        file = CrystalLLM.upload(IO::Memory.new("hello"), provider: :fakeops, filename: "notes.txt",
          purpose: "assistants")
        downloaded = CrystalLLM.download(file.id, provider: :fakeops)

        {file.id, file.provider, file.filename}.should eq({"file_1", "fakeops", "notes.txt"})
        String.new(downloaded.to_slice).should eq("hello")
        requests.map { |request| "#{request.method} #{request.resource}" }
          .should eq(["POST /v1/files", "GET /v1/files/file_1/content"])
      end
    end
  end

  describe ".animate_later" do
    it "takes a prompt, or none for models driven by their attachments" do
      FakeOps.with_server(FakeLLM.json({id: "video-1"})) do |requests|
        CrystalLLM.animate_later(model: "video-1", provider: :fakeops, with: [IO::Memory.new("png")]).id
          .should eq("video-1")
        FakeOps.body(requests.first)["prompt"]?.should be_nil
      end
    end
  end

  describe ".moderate" do
    it "takes the input positionally or attachments alone" do
      FakeOps.with_server(FakeLLM.json({id: "modr-1", results: [{flagged: false}]})) do |requests|
        CrystalLLM.moderate("Text", model: "moderator-1", provider: :fakeops).flagged?.should be_false
        CrystalLLM.moderate(model: "moderator-1", provider: :fakeops, with: IO::Memory.new("png"))

        requests.size.should eq(2)
      end
    end
  end
end
