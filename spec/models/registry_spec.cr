# ported from the transport-free parts of spec/ruby_llm/models/registry_spec.rb @ ruby_llm 2.3.0.

#
# Not ported: "closes the temporary file before renaming it over the registry,
# which Windows requires": it watches Tempfile and File.rename. FileStore
# writes the file in a `File.open` block, which closes it first.
require "../spec_helper"
require "../support/fake_providers"

private def tempdir(& : String ->) : Nil
  directory = File.tempname("crystal_llm_registry_spec")
  Dir.mkdir_p(directory)
  begin
    yield directory
  ensure
    FileUtils.rm_rf(directory)
  end
end

require "file_utils"

# Answers the catalog request with what it was given.
private class StubPublishedSource < CrystalLLM::Models::Registry::PublishedSource
  getter requested_etags = [] of String?
  property response : Response | Exception

  def initialize(@response : Response | Exception)
    super()
  end

  protected def get(etag : String?) : Response
    @requested_etags << etag
    response = @response
    raise response if response.is_a?(Exception)

    response
  end
end

private def published(status : Int32, etag : String?, body : String?) : CrystalLLM::Models::Registry::PublishedSource::Response
  CrystalLLM::Models::Registry::PublishedSource::Response.new(status, etag, body.try { |json| JSON.parse(json) })
end

private ENTRY = %({"id": "m1", "name": "Model One", "provider": "openai"})

describe CrystalLLM::Models::Registry do
  registry = CrystalLLM::Models::Registry

  describe ".cache_path" do
    it "is models.json in the cache directory" do
      registry.cache_path.should eq(File.join(CrystalLLM::Support::Utils.cache_directory.not_nil!, "models.json"))
    end
  end

  describe ".read" do
    it "reads the registry as a top-level array" do
      tempdir do |directory|
        path = File.join(directory, "models.json")
        File.write(path, "[#{ENTRY}]")
        registry.read(path).not_nil!.map(&.id).should eq(["m1"])
      end
    end

    it "reads names that are not ASCII" do
      tempdir do |directory|
        path = File.join(directory, "models.json")
        store = CrystalLLM::Models::Registry::FileStore.new(path)
        store.write([registry_model("m1", "openai", %({"name": "Modèle français"}))])

        store.read.not_nil!.first.name.should eq("Modèle français")
      end
    end

    it "is nil for a missing file" do
      registry.read("/nonexistent/crystal_llm/models.json").should be_nil
    end

    it "rejects an object envelope" do
      tempdir do |directory|
        path = File.join(directory, "models.json")
        File.write(path, %({"models": [#{ENTRY}]}))
        expect_raises(CrystalLLM::ModelRegistryError, "Model registry in #{path} must be a JSON array") do
          registry.read(path)
        end
      end
    end

    it "reports invalid JSON" do
      tempdir do |directory|
        path = File.join(directory, "models.json")
        File.write(path, "[{")
        expect_raises(CrystalLLM::ModelRegistryError, "Invalid model registry JSON in #{path}") { registry.read(path) }
      end
    end

    [%([1]), %([{"name": "No id"}]), %([{"id": "m", "provider": "p", "created_at": "soon"}])].each do |json|
      it "reports the entries of #{json} as an invalid registry" do
        tempdir do |directory|
          path = File.join(directory, "models.json")
          File.write(path, json)
          expect_raises(CrystalLLM::ModelRegistryError, "Invalid model registry entry in #{path}") { registry.read(path) }
        end
      end
    end

    it "reports an unreadable registry file" do
      tempdir do |directory|
        expect_raises(CrystalLLM::ModelRegistryError, "Could not read the model registry from #{directory}") do
          registry.read(directory)
        end
      end
    end
  end

  describe ".models_from_data" do
    it "refuses anything but an array" do
      expect_raises(CrystalLLM::ModelRegistryError, "Model registry must be a JSON array") do
        registry.models_from_data(JSON.parse("{}"))
      end
      expect_raises(CrystalLLM::ModelRegistryError, "Model registry must be a JSON array") do
        registry.models_from_data(nil)
      end
    end

    it "names the source in the error" do
      expect_raises(CrystalLLM::ModelRegistryError, "Model registry in the store must be a JSON array") do
        registry.models_from_data(JSON.parse("1"), source: "the store")
      end
    end

    it "passes Model values through untouched" do
      models = [registry_model("m1", "openai")]
      registry.models_from_data(models).should be(models)
    end
  end

  describe ".pretty_json" do
    it "writes the entries as an indented array with a final newline" do
      json = registry.pretty_json([registry_model("m1", "openai")])
      json.should start_with("[\n  {\n    \"id\": \"m1\",")
      json.should end_with("]\n")
      registry.models_from_data(JSON.parse(json)).map(&.id).should eq(["m1"])
    end
  end

  describe CrystalLLM::Models::Registry::FileStore do
    it "requires a path" do
      expect_raises(CrystalLLM::ModelRegistryError, "A model registry file path is required") do
        CrystalLLM::Models::Registry::FileStore.new("")
      end
    end

    it "accepts anything that names a path" do
      CrystalLLM::Models::Registry::FileStore.new(Path["/tmp/models.json"]).path.should eq("/tmp/models.json")
    end

    it "writes a top-level array and an adjacent ETag" do
      tempdir do |directory|
        path = File.join(directory, "nested", "models.json")
        store = CrystalLLM::Models::Registry::FileStore.new(path)

        store.write([registry_model("m1", "openai")], etag: %("abc"))

        JSON.parse(File.read(path)).as_a.size.should eq(1)
        File.read("#{path}.etag").should eq(%("abc"\n))
        store.etag.should eq(%("abc"))
        store.read.not_nil!.map(&.id).should eq(["m1"])
        Dir.children(File.dirname(path)).sort.should eq(["models.json", "models.json.etag"])
      end
    end

    it "removes the ETag when a write has none" do
      tempdir do |directory|
        path = File.join(directory, "models.json")
        store = CrystalLLM::Models::Registry::FileStore.new(path)
        store.write([registry_model("m1", "openai")], etag: "abc")
        store.write([registry_model("m2", "openai")])

        File.exists?("#{path}.etag").should be_false
        store.etag.should be_nil
        store.read.not_nil!.map(&.id).should eq(["m2"])
      end
    end

    it "leaves the registry readable and keeps the mode of an existing file" do
      tempdir do |directory|
        path = File.join(directory, "models.json")
        store = CrystalLLM::Models::Registry::FileStore.new(path)
        store.write([registry_model("m1", "openai")])
        File.info(path).permissions.owner_read?.should be_true
        File.info(path).permissions.owner_write?.should be_true
        # The mode a plain write of a new file gets under the current umask.
        other = File.join(directory, "other")
        File.write(other, "")
        File.info(path).permissions.should eq(File.info(other).permissions)

        File.chmod(path, 0o640)
        store.write([registry_model("m2", "openai")])
        File.info(path).permissions.value.should eq(0o640)
      end
    end

    describe "#etag" do
      it "is nil when the registry file does not exist" do
        tempdir do |directory|
          path = File.join(directory, "models.json")
          File.write("#{path}.etag", "abc\n")
          CrystalLLM::Models::Registry::FileStore.new(path).etag.should be_nil
        end
      end

      it "is nil when the etag file is empty or missing" do
        tempdir do |directory|
          path = File.join(directory, "models.json")
          File.write(path, "[]")
          CrystalLLM::Models::Registry::FileStore.new(path).etag.should be_nil
          File.write("#{path}.etag", "  \n")
          CrystalLLM::Models::Registry::FileStore.new(path).etag.should be_nil
        end
      end

      it "reports an unreadable etag file" do
        tempdir do |directory|
          path = File.join(directory, "models.json")
          File.write(path, "[]")
          Dir.mkdir("#{path}.etag")
          expect_raises(CrystalLLM::ModelRegistryError, "Could not read the model registry ETag") do
            CrystalLLM::Models::Registry::FileStore.new(path).etag
          end
        end
      end
    end
  end

  describe CrystalLLM::Models::Registry::PublishedSource do
    it "loads the published top-level array" do
      source = StubPublishedSource.new(published(200, %("v1"), "[#{ENTRY}]"))
      result = source.fetch

      result.models.not_nil!.map(&.id).should eq(["m1"])
      result.etag.should eq(%("v1"))
      result.not_modified.should be_false
      source.requested_etags.should eq([nil])
      source.url.should eq("https://rubyllm.com/models.json")
    end

    it "sends the cached ETag and handles an unmodified registry" do
      source = StubPublishedSource.new(published(304, %("v1"), nil))
      result = source.fetch(etag: %("v1"))

      result.models.should be_nil
      result.etag.should eq(%("v1"))
      result.not_modified.should be_true
      source.requested_etags.should eq([%("v1")])
    end

    it "keeps the requested etag when the catalog has not changed" do
      StubPublishedSource.new(published(304, nil, nil)).fetch(etag: "mine").etag.should eq("mine")
    end

    it "raises when the published catalog is empty" do
      expect_raises(CrystalLLM::ModelRegistryError, "Published model registry is empty") do
        StubPublishedSource.new(published(200, nil, "[]")).fetch
      end
    end

    it "rejects a catalog that is not an array" do
      expect_raises(CrystalLLM::ModelRegistryError, "must be a JSON array") do
        StubPublishedSource.new(published(200, nil, %({"error": "nope"}))).fetch
      end
    end

    it "wraps a transport failure" do
      source = StubPublishedSource.new(IO::TimeoutError.new("read timed out"))
      message = "Could not refresh the model registry from https://rubyllm.com/models.json: read timed out"
      expect_raises(CrystalLLM::ModelRegistryError, message) { source.fetch }
    end

    it "cannot fetch on its own until the transport is ported" do
      expect_raises(CrystalLLM::ModelRegistryError, "Could not refresh the model registry") do
        CrystalLLM::Models::Registry::PublishedSource.new.fetch
      end
    end
  end
end
