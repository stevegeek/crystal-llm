# ported from spec/ruby_llm/cached_content_spec.rb @ ruby_llm 2.3.0

require "./spec_helper"
require "./support/fake_operations"

private def cache_reply(expires_at : String = "2030-01-01T00:05:00Z")
  FakeLLM.json({name: "cachedContents/abc123", model: "cache-1", created_at: "2030-01-01T00:00:00Z",
                expires_at: expires_at, tokens: 4096})
end

describe CrystalLLM::CachedContent do
  describe "explicit caching round-trip" do
    it "creates, extends, and deletes a cache" do
      replies = [cache_reply, cache_reply("2030-01-01T00:10:00Z"), FakeLLM.json({} of String => String)]
      FakeOps.with_server(replies) do |requests|
        cache = CrystalLLM.cache("A long, stable prefix", model: "cache-1", provider: :fakeops, ttl: 300,
          instructions: "You are a meticulous release engineer.", with: IO::Memory.new("%PDF-1.4"))

        cache.name.should eq("cachedContents/abc123")
        cache.model.should eq("cache-1")
        cache.provider.should eq("fakeops")
        cache.tokens.should eq(4096)
        cache.created_at.should eq(Time.utc(2030, 1, 1))
        cache.expires_at.should eq(Time.utc(2030, 1, 1, 0, 5))
        cache.metadata["name"].should eq("cachedContents/abc123")
        cache.inspect.should contain(%(name: "cachedContents/abc123", model: "cache-1", provider: "fakeops"))

        cache.renew(ttl: 10.minutes).should be(cache)
        cache.expires_at.should eq(Time.utc(2030, 1, 1, 0, 10))
        cache.metadata["expires_at"].should eq("2030-01-01T00:10:00Z")
        cache.delete.should be(cache)

        requests.map { |request| "#{request.method} #{request.resource}" }.should eq(
          ["POST /v1/caches", "PATCH /v1/caches/cachedContents/abc123", "DELETE /v1/caches/cachedContents/abc123"])
        body = FakeOps.body(requests.first)
        {body["model"], body["content"], body["ttl"], body["instructions"]}
          .should eq({"cache-1", "A long, stable prefix", "5m", "You are a meticulous release engineer."})
        body["attachments"].as_a.size.should eq(1)
        FakeOps.body(requests[1]).should eq(JSON.parse(%({"ttl": "10m"})))
      end
    end

    it "takes the lifetime in seconds or in the provider's own words" do
      FakeOps.with_server(cache_reply) do |requests|
        cache = CrystalLLM::CachedContent.create("Prefix", model: "cache-1", provider: :fakeops, ttl: "120s")
        cache.renew(ttl: 600)

        FakeOps.body(requests[0])["ttl"].should eq("120s")
        FakeOps.body(requests[1])["ttl"].should eq("10m")
      end
    end

    it "finds an existing cache by name" do
      FakeOps.with_server(cache_reply) do |requests|
        found = CrystalLLM::CachedContent.find("cachedContents/abc123", provider: :fakeops)

        {found.name, found.tokens, found.provider}.should eq({"cachedContents/abc123", 4096, "fakeops"})
        {requests.first.method, requests.first.resource}.should eq({"GET", "/v1/caches/cachedContents/abc123"})
      end
    end

    it "finds a cache through the provider of the default model" do
      FakeOps.with_server(cache_reply) do |_requests|
        FakeOps.register_models("default-chat")
        CrystalLLM.config.default_model = "default-chat"

        CrystalLLM::CachedContent.find("cachedContents/abc123").provider.should eq("fakeops")
      end
    end

    it "takes its configuration from a context" do
      FakeOps.with_server(cache_reply) do |requests|
        config = CrystalLLM.config.dup
        config.fakeops_api_key = "isolated-key"
        context = CrystalLLM::Context.new(config)

        CrystalLLM.cache("Prefix", model: "cache-1", provider: :fakeops, context: context)
        CrystalLLM::CachedContent.find("cachedContents/abc123", provider: :fakeops, context: context)

        requests.map(&.headers["Authorization"]).should eq(["Bearer isolated-key", "Bearer isolated-key"])
      end
    end
  end

  describe "unsupported providers" do
    it "raises a clear error for providers without explicit caching" do
      FakeLLM.register
      CrystalLLM.config.fake_api_key = "fake-key"
      CrystalLLM.config.model_registry_store = FakeOps::RegistryStore.new([FakeLLM.model])
      CrystalLLM::Models.reset!

      expect_raises(CrystalLLM::Error, "Fake doesn't support explicit content caching") do
        CrystalLLM.cache("Some text", model: "fake-1", provider: :fake)
      end
    end
  end

  it "is built from the provider's slug when it has no provider to call" do
    cache = CrystalLLM::CachedContent.new(name: "cachedContents/abc123", provider: :gemini)

    {cache.provider, cache.model, cache.tokens, cache.metadata}
      .should eq({"gemini", nil, nil, {} of String => JSON::Any})
    expect_raises(CrystalLLM::Error, "This cached content was built without a provider") { cache.delete }
    expect_raises(CrystalLLM::Error, "This cached content was built without a provider") { cache.renew(ttl: 60) }
  end
end
