# ported from spec/ruby_llm/protocols/vertexai/files_spec.rb @ ruby_llm 2.3.0. Cloud
# Storage is served by a local server speaking its JSON API, where ruby_llm
# stubs the google-cloud-storage client. files_storage_clients_spec.rb, about
# that gem's client cache, has no counterpart.

require "../../spec_helper"
require "../../support/stub_server"
require "../../support/vertexai_provider"

# Runs the block with the Files protocol of a provider whose Cloud Storage
# requests go to a local server, the storage it holds, and the requests it
# received.
private def with_files(& : CrystalLLM::Protocols::VertexAI::Files, VertexSpec::Storage, Array(TransportSpec::Request) ->) : Nil
  router = VertexSpec::Router.new
  storage = VertexSpec::Storage.new
  storage.mount(router)
  VertexSpec.with_server(router.handler, "global") do |provider, requests, base|
    VertexSpec.hosts["https://storage.googleapis.com"] = "#{base}/storage"
    provider.config.vertexai_batch_gcs_uri = "gs://crystal-llm-test/batches/"
    yield CrystalLLM::Protocols::VertexAI::Files.new(provider), storage, requests
  end
end

private def io(text : String) : IO::Memory
  IO::Memory.new(text)
end

describe CrystalLLM::Protocols::VertexAI::Files do
  describe "#upload" do
    it "writes the file under the configured prefix" do
      with_files do |files, storage, requests|
        file = files.upload(io(%({"a":1})), filename: "batch.jsonl")

        file.uri.not_nil!.should match(/\Ags:\/\/crystal-llm-test\/batches\/crystal_llm_uploads\/[0-9a-f]{16}\/batch\.jsonl\z/)
        file.id.should eq(file.uri)
        file.byte_size.should eq(7)
        file.mime_type.should eq("application/jsonl")
        file.provider.should eq("vertexai")
        key, content = storage.objects.first
        key.should match(/\Acrystal-llm-test\/batches\/crystal_llm_uploads\//)
        content.should eq(%({"a":1}))
        storage.content_types[key].should eq("application/jsonl")
        upload = requests.find! { |request| request.method == "POST" }
        upload.headers["Authorization"].should eq("Bearer test-token")
        upload.resource.should contain("uploadType=multipart")
      end
    end

    it "honours an explicit destination and content type" do
      with_files do |files, storage|
        file = files.upload(io("x"), filename: "batch.jsonl", uri: "gs://other/in.jsonl", content_type: "text/plain")

        file.uri.should eq("gs://other/in.jsonl")
        storage.objects["other/in.jsonl"].should eq("x")
        storage.content_types["other/in.jsonl"].should eq("text/plain")
      end
    end

    it "keeps spaces and non-ASCII in the object name" do
      with_files do |files, storage|
        file = files.upload(io("x"), filename: "Q3 übersicht.pdf")

        file.uri.not_nil!.should end_with("/Q3 übersicht.pdf")
        key = storage.objects.keys.first
        key.should end_with("/Q3 übersicht.pdf")
        storage.content_types[key].should eq("application/pdf")
      end
    end

    it "sends provider options as fields of the object" do
      with_files do |files, storage|
        files.upload(io("x"), filename: "batch.jsonl",
          provider_options: CrystalLLM::Support::JSONValue.object(cacheControl: "no-cache", metadata: {team: "ml"},
            name: "elsewhere", contentType: "image/png"))

        resource = storage.resources.values.first
        resource["cacheControl"].should eq("no-cache")
        resource["metadata"].should eq(JSON.parse(%({"team": "ml"})))
        resource["name"].as_s.should end_with("/batch.jsonl")
        resource["contentType"].should eq("application/jsonl")
      end
    end

    it "requires a configured bucket prefix" do
      with_files do |files|
        files.config.vertexai_batch_gcs_uri = nil

        expect_raises(CrystalLLM::ConfigurationError, /Set vertexai_batch_gcs_uri/) do
          files.upload(io("x"), filename: "batch.jsonl")
        end
      end
    end

    it "rejects a destination that is not a gs URI" do
      with_files do |files|
        expect_raises(ArgumentError, /Expected a gs:\/\/ URI/) do
          files.upload(io("x"), filename: "batch.jsonl", uri: "s3://bucket/in.jsonl")
        end
      end
    end

    it "takes no purpose or expiry, which Cloud Storage has no use for" do
      with_files do |files|
        files.rejected_options("upload").should eq(%w[purpose expires_in])
      end
    end
  end

  describe "#find" do
    it "reads the object metadata" do
      with_files do |files, storage|
        storage.objects["crystal-llm-test/batches/out.jsonl"] = "x" * 42
        storage.content_types["crystal-llm-test/batches/out.jsonl"] = "application/jsonl"

        file = files.find("gs://crystal-llm-test/batches/out.jsonl")

        file.filename.should eq("out.jsonl")
        file.byte_size.should eq(42)
        file.created_at.should eq(Time.unix(0))
        file.mime_type.should eq("application/jsonl")
      end
    end

    it "raises when the object is missing" do
      with_files do |files|
        expect_raises(CrystalLLM::Error, /GCS object not found/) { files.find("gs://crystal-llm-test/batches/out.jsonl") }
      end
    end
  end

  describe "#download" do
    it "reads the object body" do
      with_files do |files, storage|
        storage.objects["crystal-llm-test/batches/out.jsonl"] = "contents"

        files.download("gs://crystal-llm-test/batches/out.jsonl").should eq("contents")
      end
    end

    it "raises when the object is missing" do
      with_files do |files|
        expect_raises(CrystalLLM::Error, /GCS object not found/) do
          files.download("gs://crystal-llm-test/batches/out.jsonl")
        end
      end
    end
  end

  describe "#list_uris" do
    it "lists every object under the prefix" do
      with_files do |files, storage|
        storage.objects["crystal-llm-test/batches/a.jsonl"] = "a"
        storage.objects["crystal-llm-test/batches/b.jsonl"] = "b"
        storage.objects["crystal-llm-test/other/c.jsonl"] = "c"

        files.list_uris("gs://crystal-llm-test/batches/")
          .should eq(%w[gs://crystal-llm-test/batches/a.jsonl gs://crystal-llm-test/batches/b.jsonl])
      end
    end
  end

  describe "#list" do
    it "accepts a prefix to list, unlike other providers" do
      with_files do |files|
        files.rejected_options("list").should be_empty
        files.rejected_options("upload").should eq(%w[purpose expires_in])
        files.rejected_options("download").should be_empty
      end
    end

    it "lists the configured batch prefix as uploaded files by default" do
      with_files do |files, storage|
        storage.objects["crystal-llm-test/batches/in.jsonl"] = "x" * 42
        storage.content_types["crystal-llm-test/batches/in.jsonl"] = "application/jsonl"
        storage.objects["crystal-llm-test/other.jsonl"] = "x"

        listed = files.list.to_a

        listed.size.should eq(1)
        file = listed.first
        file.id.should eq("gs://crystal-llm-test/batches/in.jsonl")
        file.uri.should eq("gs://crystal-llm-test/batches/in.jsonl")
        file.provider.should eq("vertexai")
        file.filename.should eq("in.jsonl")
        file.byte_size.should eq(42)
        file.created_at.should eq(Time.unix(0))
        file.mime_type.should eq("application/jsonl")
      end
    end
  end

  describe "#delete" do
    uri = "gs://crystal-llm-test/batches/in.jsonl"

    it "deletes the object" do
      with_files do |files, storage|
        storage.objects["crystal-llm-test/batches/in.jsonl"] = "x"

        files.delete(uri)

        storage.objects.should be_empty
      end
    end

    it "raises when the object is missing" do
      with_files do |files|
        expect_raises(CrystalLLM::Error, "GCS object not found: #{uri}") { files.delete(uri) }
      end
    end

    it "forgets an upload whose object is already gone" do
      with_files do |files|
        StubRecords.use do |records|
          expect_raises(CrystalLLM::Error, "GCS object not found: #{uri}") { files.provider.delete_file(uri) }

          records.forgotten.should eq([{uri, "vertexai", files.provider.account_identity}])
        end
      end
    end

    it "forgets an upload whose object disappears before the delete" do
      with_files do |files, storage|
        storage.objects["crystal-llm-test/batches/in.jsonl"] = "x"
        storage.vanishing = true
        StubRecords.use do |records|
          expect_raises(CrystalLLM::Error, "GCS object not found: #{uri}") { files.provider.delete_file(uri) }

          records.forgotten.should eq([{uri, "vertexai", files.provider.account_identity}])
        end
      end
    end

    it "keeps the records when the bucket is missing" do
      with_files do |files|
        StubRecords.use do |records|
          expect_raises(CrystalLLM::Error, /GCS bucket not found/) do
            files.provider.delete_file("gs://missing/batches/in.jsonl")
          end

          records.forgotten.should be_empty
        end
      end
    end
  end

  describe "bucket resolution" do
    it "raises when the bucket does not exist" do
      with_files do |files|
        expect_raises(CrystalLLM::Error, /GCS bucket not found: missing/) { files.find("gs://missing/out.jsonl") }
      end
    end
  end

  it "is the provider's file protocol" do
    with_files do |files, storage|
      provider = files.provider
      storage.objects["crystal-llm-test/batches/out.jsonl"] = "contents"

      provider.files?.should be_true
      provider.download_file("gs://crystal-llm-test/batches/out.jsonl").should eq("contents")
      provider.upload_file(io("y"), filename: "z.txt", uri: "gs://crystal-llm-test/z.txt").uri
        .should eq("gs://crystal-llm-test/z.txt")
      expect_raises(ArgumentError, /purpose/) do
        provider.upload_file(io("y"), filename: "z.txt", purpose: "batch")
      end
    end
  end
end
