# ported from the refresh examples of spec/ruby_llm/models/registry_spec.rb and
# spec/ruby_llm/models_merge_spec.rb @ ruby_llm 2.3.0.

require "./spec_helper"
require "./support/fake_providers"
require "file_utils"

# Answers every catalog request from a queue of results.
private class QueuedPublishedSource < CrystalLLM::Models::Registry::PublishedSource
  getter requested_etags = [] of String?

  def initialize(@results : Array(Result | Exception))
    super()
  end

  def fetch(*, etag : String? = nil) : Result
    @requested_etags << etag
    result = @results.shift
    raise result if result.is_a?(Exception)

    result
  end
end

private def fresh(models : Array(CrystalLLM::Model), etag : String? = %("v1")) : CrystalLLM::Models::Registry::PublishedSource::Result
  CrystalLLM::Models::Registry::PublishedSource::Result.new(models, etag, false)
end

private def unchanged(etag : String? = %("v1")) : CrystalLLM::Models::Registry::PublishedSource::Result
  CrystalLLM::Models::Registry::PublishedSource::Result.new(nil, etag, true)
end

private def publish(*results) : QueuedPublishedSource
  queue = [] of CrystalLLM::Models::Registry::PublishedSource::Result | Exception
  results.each { |result| queue << result }
  source = QueuedPublishedSource.new(queue)
  CrystalLLM::Models.published_source = source
  source
end

private def with_registry_file(& : String ->) : Nil
  directory = File.tempname("crystal_llm_refresh_spec")
  Dir.mkdir_p(directory)
  begin
    path = File.join(directory, "models.json")
    CrystalLLM.config.model_registry_file = path
    yield path
  ensure
    FileUtils.rm_rf(directory)
  end
end

private class ReadOnlyStore < CrystalLLM::Models::Registry::Store
  def initialize(@models : Array(CrystalLLM::Model))
  end

  def read : Array(CrystalLLM::Model)
    @models
  end
end

# Keeps what it is given, plus an unlisted model the merge knows nothing of.
private class WritableStore < CrystalLLM::Models::Registry::Store
  getter written : Array(CrystalLLM::Model)? = nil
  property failure : Exception? = nil
  property on_write : Proc(Nil)? = nil

  def read : Array(CrystalLLM::Model)
    stored = @written
    return [] of CrystalLLM::Model unless stored

    stored + [registry_model("retired", "alpha", %({"unlisted_at": "2026-01-01 00:00:00 UTC"}))]
  end

  def write(registry : CrystalLLM::Models) : Nil
    @failure.try { |error| raise error }
    @on_write.try(&.call)
    @written = registry.all
  end

  def description : String
    "the spec database"
  end
end

private class NamelessStore < CrystalLLM::Models::Registry::Store
  def read : Array(CrystalLLM::Model)
    [] of CrystalLLM::Model
  end

  def write(registry : CrystalLLM::Models) : Nil
    raise IO::Error.new("disk full")
  end
end

describe CrystalLLM::Models do
  describe "#refresh" do
    it "updates models and returns a chainable Models instance" do
      with_registry_file do |_path|
        publish(fresh([registry_model("published", "alpha")]))
        models = CrystalLLM::Models.new([registry_model("stale", "alpha")])

        models.refresh.should be(models)
        models.map(&.id).should eq(["published"])
      end
    end

    it "works as a class method too" do
      with_registry_file do |_path|
        publish(fresh([registry_model("published", "alpha")]))
        CrystalLLM.config.model_registry_store = ReadOnlyStore.new([registry_model("stale", "alpha")])
        CrystalLLM::Models.reset!
        CrystalLLM.models.map(&.id).should eq(["stale"])
        CrystalLLM.config.model_registry_store = nil

        CrystalLLM::Models.refresh.should be(CrystalLLM.models)
        CrystalLLM.models.map(&.id).should eq(["published"])
      end
    end

    it "persists a successful refresh and reuses its ETag" do
      with_registry_file do |path|
        source = publish(fresh([registry_model("published", "alpha")], %("v1")), unchanged(%("v1")))
        models = CrystalLLM::Models.new([] of CrystalLLM::Model)

        models.refresh
        JSON.parse(File.read(path)).as_a.map(&.["id"].as_s).should eq(["published"])
        JSON.parse(File.read("#{path}.published.json")).as_a.map(&.["id"].as_s).should eq(["published"])
        File.read("#{path}.etag").should eq(%("v1"\n))

        models.refresh
        source.requested_etags.should eq([nil, %("v1")])
        models.map(&.id).should eq(["published"])
      end
    end

    it "reports what it did on the instrumentation event" do
      with_registry_file do |_path|
        instrumenter = CaptureInstrumenter.new
        CrystalLLM.config.instrumenter = instrumenter
        CrystalLLM::Provider.register(:alpha, SpecAlphaProvider)
        CrystalLLM.config.spec_alpha_api_key = "key"
        SpecAlphaProvider.listing = IO::TimeoutError.new("timed out")
        publish(fresh([registry_model("published", "beta")]))

        CrystalLLM::Models.new([] of CrystalLLM::Model).refresh(remote_only: true)

        name, payload = instrumenter.events.last
        name.should eq("models.refresh.crystal_llm")
        payload["remote_only"].should eq(true)
        payload["model_count"].should eq(1)
        payload["not_modified"].should eq(false)
        payload["failed_providers"].should eq(["alpha"])
        CrystalLLM::Models.last_provider_failures.not_nil!.map(&.name).should eq(["Alpha"])
      end
    end

    it "merges what configured providers list, and keeps what nobody answered for" do
      with_registry_file do |_path|
        CrystalLLM::Provider.register(:alpha, SpecAlphaProvider)
        CrystalLLM::Provider.register(:beta, SpecBetaProvider)
        CrystalLLM::Provider.register(:local, SpecLocalProvider)
        CrystalLLM.config.spec_alpha_api_key = "key"
        CrystalLLM.config.spec_beta_api_key = "key"
        CrystalLLM.config.spec_local_api_base = "http://localhost"
        SpecAlphaProvider.listing = [registry_model("alpha-new", "alpha")]
        publish(fresh([registry_model("published", "gamma"), registry_model("alpha-new", "alpha", %({"family": "catalog"}))]))
        models = CrystalLLM::Models.new([
          registry_model("alpha-old", "alpha"), registry_model("beta-old", "beta"),
          registry_model("gamma-old", "gamma"), registry_model("local-old", "local"),
        ])

        models.refresh(remote_only: true)

        # alpha answered and gamma is covered by the catalog: their old models
        # go. beta listed nothing and local was never asked: theirs stay.
        models.map(&.id).sort.should eq(%w[alpha-new beta-old local-old published])
        models.find("alpha-new").family.should eq("catalog")
      end
    end

    it "prunes and refreshes on a not-modified answer just as it does on a fresh one" do
      with_registry_file do |path|
        publish(fresh([registry_model("published", "gamma")]), unchanged)
        models = CrystalLLM::Models.new([] of CrystalLLM::Model)
        models.refresh
        models.load_from_json(path)

        instrumenter = CaptureInstrumenter.new
        CrystalLLM.config.instrumenter = instrumenter
        models.refresh

        models.map(&.id).should eq(["published"])
        instrumenter.events.last[1]["not_modified"].should eq(true)
      end
    end

    it "fetches the whole catalog again when the snapshot behind the ETag is gone" do
      with_registry_file do |path|
        source = publish(fresh([registry_model("v1", "gamma")]), fresh([registry_model("v2", "gamma")], %("v2")))
        models = CrystalLLM::Models.new([] of CrystalLLM::Model)
        models.refresh
        File.delete("#{path}.published.json")

        models.refresh

        source.requested_etags.should eq([nil, nil])
        models.map(&.id).should eq(["v2"])
      end
    end

    it "asks again without an ETag when an unchanged answer has no snapshot to stand on" do
      with_registry_file do |path|
        source = publish(fresh([registry_model("v1", "gamma")]), unchanged, fresh([registry_model("v2", "gamma")]))
        models = CrystalLLM::Models.new([] of CrystalLLM::Model)
        models.refresh
        File.write("#{path}.published.json", "{ corrupt")

        models.refresh

        source.requested_etags.should eq([nil, nil, nil])
        models.map(&.id).should eq(["v2"])
      end
    end

    it "raises on a fetch failure without changing the in-memory registry" do
      with_registry_file do |_path|
        publish(CrystalLLM::ModelRegistryError.new("Could not refresh the model registry"))
        models = CrystalLLM::Models.new([registry_model("kept", "alpha")])

        expect_raises(CrystalLLM::ModelRegistryError, "Could not refresh") { models.refresh }
        models.map(&.id).should eq(["kept"])
      end
    end

    it "raises on a cache write failure without changing the in-memory registry" do
      with_registry_file do |path|
        Dir.mkdir_p(path)
        publish(fresh([registry_model("published", "alpha")]))
        models = CrystalLLM::Models.new([registry_model("kept", "alpha")])

        expect_raises(CrystalLLM::ModelRegistryError, "Could not save the model registry to #{path}") { models.refresh }
        models.map(&.id).should eq(["kept"])
      end
    end

    it "rejects a configuration with nowhere to write" do
      CrystalLLM.config.model_registry_file = nil
      publish(fresh([registry_model("published", "alpha")]))

      expect_raises(CrystalLLM::ModelRegistryError, "No writable model registry store is configured") do
        CrystalLLM::Models.new([] of CrystalLLM::Model).refresh
      end
    end

    it "keeps the catalogs providers ship out of the main file cache" do
      with_registry_file do |path|
        shipped = "#{path}.alpha.json"
        CrystalLLM::Models::Registry::FileStore.new(shipped).write([registry_model("alpha-shipped", "alpha")])
        CrystalLLM::Provider.register(:alpha, SpecAlphaProvider, models: shipped)
        publish(fresh([registry_model("published", "gamma")]))
        models = CrystalLLM::Models.new([] of CrystalLLM::Model)

        models.refresh

        models.map(&.id).should eq(%w[alpha-shipped published])
        JSON.parse(File.read(path)).as_a.map(&.["id"].as_s).should eq(["published"])
      end
    end
  end

  describe "#refresh with a model registry store" do
    it "writes through the store and adopts what it reports, keeping the unlisted models the merge dropped" do
      store = WritableStore.new
      CrystalLLM.config.model_registry_store = store
      publish(fresh([registry_model("published", "alpha")]))
      models = CrystalLLM::Models.new([] of CrystalLLM::Model)

      models.refresh

      store.written.not_nil!.map(&.id).should eq(["published"])
      models.map(&.id).should eq(["published"])
      models.unlisted.map(&.id).should eq(["retired"])
      models.find("retired").unlisted?.should be_true
    end

    it "persists a candidate before changing the in-memory registry" do
      store = WritableStore.new
      CrystalLLM.config.model_registry_store = store
      publish(fresh([registry_model("new-model", "alpha")]))
      models = CrystalLLM::Models.new([registry_model("old-model", "alpha")])
      during = [] of String
      store.on_write = -> { during.concat(models.all.map(&.id)); nil }

      models.refresh

      during.should eq(["old-model"])
      store.written.not_nil!.map(&.id).should eq(["new-model"])
      models.all.map(&.id).should eq(["new-model"])
    end

    it "writes the catalogs providers ship through the store" do
      path = File.tempname("crystal_llm_shipped", ".json")
      begin
        CrystalLLM::Models::Registry::FileStore.new(path).write([registry_model("alpha-shipped", "alpha")])
        CrystalLLM::Provider.register(:alpha, SpecAlphaProvider, models: path)
        store = WritableStore.new
        CrystalLLM.config.model_registry_store = store
        publish(fresh([registry_model("published", "gamma")]))

        CrystalLLM::Models.new([] of CrystalLLM::Model).refresh

        store.written.not_nil!.map(&.id).should eq(%w[alpha-shipped published])
      ensure
        File.delete?(path)
      end
    end

    it "rejects a read-only store" do
      CrystalLLM.config.model_registry_store = ReadOnlyStore.new([registry_model("kept", "alpha")])
      publish(fresh([registry_model("published", "alpha")]))
      models = CrystalLLM::Models.new([registry_model("kept", "alpha")])

      expect_raises(CrystalLLM::ModelRegistryError, "Model registry store ReadOnlyStore is read-only") { models.refresh }
      models.map(&.id).should eq(["kept"])
    end

    it "names the store in the error when writing blows up" do
      store = WritableStore.new
      store.failure = IO::Error.new("connection lost")
      CrystalLLM.config.model_registry_store = store
      publish(fresh([registry_model("published", "alpha")]))
      models = CrystalLLM::Models.new([registry_model("kept", "alpha")])

      message = "Could not save the model registry to the spec database: connection lost"
      expect_raises(CrystalLLM::ModelRegistryError, message) { models.refresh }
      models.map(&.id).should eq(["kept"])
    end

    it "falls back to the store class name when it has no description" do
      CrystalLLM.config.model_registry_store = NamelessStore.new
      publish(fresh([registry_model("published", "alpha")]))

      expect_raises(CrystalLLM::ModelRegistryError, "Could not save the model registry to NamelessStore: disk full") do
        CrystalLLM::Models.new([] of CrystalLLM::Model).refresh
      end
    end
  end
end
