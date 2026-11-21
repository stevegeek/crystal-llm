# ported from the Azure examples of spec/ruby_llm/protocols/files_spec.rb and
# files_provider_options_spec.rb @ ruby_llm 2.2.3.
require "../../spec_helper"
require "../../support/azure_provider"

private FIXTURE = File.join(AzureSpec::FIXTURES, "ruby.txt")

describe CrystalLLM::Protocols::Azure::Files do
  it "uses Azure OpenAI v1 files endpoints" do
    protocol = AzureSpec::Files.new(AzureSpec.provider("https://example.openai.azure.com", api_key: "test"))

    protocol.probe_files_url.should eq("https://example.openai.azure.com/openai/v1/files")
    AzureSpec.provider.files?.should be_true
  end

  it "uploads under the openai/v1 base" do
    AzureSpec.with_server(FakeLLM.json({id: "file_1", filename: "ruby.txt", purpose: "assistants"})) do |base, requests|
      file = AzureSpec.provider(base).upload_file(FIXTURE, purpose: "assistants")

      file.id.should eq("file_1")
      file.provider.should eq("azure")
      requests.first.resource.should eq("/openai/v1/files")
      requests.first.headers["api-key"].should eq("azure-key")
    end
  end

  it "sends an unknown option in the form, before the file" do
    AzureSpec.with_server(FakeLLM.json({id: "file_1", filename: "ruby.txt"})) do |base, requests|
      AzureSpec.provider(base).upload_file(FIXTURE, provider_options: AzureSpec.json({anything: 1}).as_h)

      names = AzureSpec.field_names(requests.first.body)
      names.should contain("anything")
      names.last.should eq("file")
    end
  end

  it "never lets an option replace the file part" do
    AzureSpec.with_server(FakeLLM.json({id: "file_1", filename: "ruby.txt"})) do |base, requests|
      AzureSpec.provider(base).upload_file(FIXTURE, provider_options: AzureSpec.json({file: "replaced"}).as_h)

      body = requests.first.body
      AzureSpec.field_names(body).count("file").should eq(1)
      body.should_not contain("replaced")
      body.should contain(File.read(FIXTURE))
    end
  end
end
