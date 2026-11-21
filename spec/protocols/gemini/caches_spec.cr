# ported from spec/ruby_llm/protocols/gemini/caches_spec.rb @ ruby_llm 2.2.3.

require "../../spec_helper"
require "../../support/gemini_provider"
require "../../../src/crystal_llm/providers/vertexai"

private MODEL = "gemini-2.5-flash"

# Reads the private helpers ruby_llm's examples call with `send`.
private class ExposedGemini < CrystalLLM::Protocols::Gemini
  def exposed_cache_name(name : String | CrystalLLM::CachedContent) : String
    cache_name(name)
  end
end

private def json(text : String) : JSON::Any
  JSON.parse(text)
end

private def protocol(provider : CrystalLLM::Provider = GeminiSpec.provider) : ExposedGemini
  ExposedGemini.new(provider, GeminiSpec.model(MODEL))
end

private def no_attachments : Array(CrystalLLM::Attachment)
  [] of CrystalLLM::Attachment
end

private RESOURCE = %({
  "name": "cachedContents/abc123",
  "model": "models/gemini-2.5-flash",
  "createTime": "2026-08-11T10:00:00Z",
  "expireTime": "2026-08-11T11:00:00Z",
  "usageMetadata": {"totalTokenCount": 7809}
})

describe CrystalLLM::Protocols::Gemini::Caches do
  describe "#render_cache_payload" do
    it "renders the model, contents, system instruction, and ttl" do
      payload = protocol.render_cache_payload("A long stable prefix.", model: MODEL, ttl: 300_i64,
        instructions: "You are a careful analyst.", attachments: no_attachments)

      payload.should eq(json(%({
        "model": "models/gemini-2.5-flash",
        "contents": [{"role": "user", "parts": [{"text": "A long stable prefix."}]}],
        "systemInstruction": {"parts": [{"text": "You are a careful analyst."}]},
        "ttl": "300s"
      })).as_h)
    end

    it "omits system instruction and ttl when not given" do
      payload = protocol.render_cache_payload("Prefix.", model: MODEL, attachments: no_attachments)

      payload.keys.should eq(%w[model contents])
    end

    it "formats attachments through the Gemini media handling" do
      attachment = CrystalLLM::Attachment.new(IO::Memory.new("fake-png"), filename: "diagram.png")

      payload = protocol.render_cache_payload("See the diagram.", model: MODEL, attachments: [attachment])

      parts = payload["contents"][0]["parts"].as_a
      parts.first.should eq(json(%({"text": "See the diagram."})))
      parts.last["inline_data"]["mime_type"].should eq("image/png")
    end

    it "passes duration strings through as ttl" do
      payload = protocol.render_cache_payload("Prefix.", model: MODEL, ttl: "450s", attachments: no_attachments)

      payload["ttl"].should eq("450s")
    end

    # Additions.
    it "renders a span as whole seconds" do
      payload = protocol.render_cache_payload("Prefix.", model: MODEL, ttl: 90.minutes, attachments: no_attachments)
      payload["ttl"].should eq("5400s")

      payload = protocol.render_cache_payload("Prefix.", model: MODEL, ttl: 1500.milliseconds,
        attachments: no_attachments)
      payload["ttl"].should eq("1s")
    end

    it "caches attachments without a text" do
      attachment = CrystalLLM::Attachment.new(IO::Memory.new("fake-png"), filename: "diagram.png")

      payload = protocol.render_cache_payload(nil, model: MODEL, attachments: [attachment])

      payload["contents"][0]["role"].should eq("user")
      payload["contents"][0]["parts"].as_a.map(&.as_h.keys).should eq([["inline_data"]])
    end
  end

  describe "#render_cache_update_payload" do
    it "converts numeric ttls into duration strings" do
      protocol.render_cache_update_payload(ttl: 600_i64).should eq(json(%({"ttl": "600s"})).as_h)
    end

    # Additions.
    it "passes a duration string through, renders a span, and takes no ttl as none left" do
      protocol.render_cache_update_payload(ttl: "720s").should eq(json(%({"ttl": "720s"})).as_h)
      protocol.render_cache_update_payload(ttl: 2.hours).should eq(json(%({"ttl": "7200s"})).as_h)
      protocol.render_cache_update_payload(ttl: nil).should eq(json(%({"ttl": "0s"})).as_h)
    end
  end

  describe "#parse_cache_response" do
    it "builds a CachedContent from the resource" do
      cache = protocol.parse_cache_response(json(RESOURCE))

      cache.should be_a(CrystalLLM::CachedContent)
      cache.name.should eq("cachedContents/abc123")
      cache.model.should eq("gemini-2.5-flash")
      cache.provider.should eq("gemini")
      cache.created_at.should eq(Time.utc(2026, 8, 11, 10, 0, 0))
      cache.expires_at.should eq(Time.utc(2026, 8, 11, 11, 0, 0))
      cache.tokens.should eq(7809)
      cache.metadata.should eq(json(RESOURCE).as_h)
    end

    # Additions.
    it "leaves out what the resource does not report" do
      cache = protocol.parse_cache_response(json(%({"name": "cachedContents/abc123"})))

      cache.name.should eq("cachedContents/abc123")
      cache.model.should be_nil
      cache.created_at.should be_nil
      cache.expires_at.should be_nil
      cache.tokens.should be_nil
    end

    # Ruby's `split('/').last` skips the empty pieces a slash leaves at the end.
    it "reads the model id after the last slash" do
      {"models/gemini-2.5-flash/" => "gemini-2.5-flash", "/" => nil, "" => nil}.each do |model, expected|
        protocol.parse_cache_response(json({name: "cachedContents/abc123", model: model}.to_json)).model
          .should eq(expected)
      end
    end

    it "reads timestamps with fractional seconds and offsets" do
      cache = protocol.parse_cache_response(json(%({"name": "cachedContents/abc123", "model": "gemini-2.5-flash",
        "createTime": "2026-08-11T10:00:00.123456Z", "expireTime": "2026-08-11T13:00:00+02:00"})))

      cache.model.should eq("gemini-2.5-flash")
      cache.created_at.should eq(Time.utc(2026, 8, 11, 10, 0, 0, nanosecond: 123_456_000))
      cache.expires_at.should eq(Time.utc(2026, 8, 11, 11, 0, 0))
    end
  end

  describe "#cache_name" do
    it "prefixes bare ids with the collection name" do
      protocol.exposed_cache_name("abc123").should eq("cachedContents/abc123")
    end

    it "keeps full resource names unchanged" do
      protocol.exposed_cache_name("cachedContents/abc123").should eq("cachedContents/abc123")
    end

    it "unwraps CachedContent instances" do
      cache = CrystalLLM::CachedContent.new(name: "cachedContents/abc123")

      protocol.exposed_cache_name(cache).should eq("cachedContents/abc123")
    end
  end

  # Additions.
  describe "#caches_url and #cache_url" do
    it "names the collection and a resource in it" do
      protocol.caches_url.should eq("cachedContents")
      protocol.cache_url("abc123").should eq("cachedContents/abc123")
      protocol.cache_url("cachedContents/abc123").should eq("cachedContents/abc123")
    end
  end

  # Additions: the operations through the provider and a local server.
  describe "through the provider" do
    it "creates a cache" do
      GeminiSpec.with_server(FakeLLM.json(RESOURCE)) do |provider, requests|
        cache = provider.cache_content("A long stable prefix.", model: GeminiSpec.model(MODEL), ttl: 300_i64,
          instructions: "You are a careful analyst.",
          with: CrystalLLM::Attachment.new(IO::Memory.new("fake-png"), filename: "diagram.png"))

        requests.size.should eq(1)
        requests.first.method.should eq("POST")
        requests.first.resource.should eq("/v1beta/cachedContents")
        requests.first.headers["x-goog-api-key"].should eq("test-key")
        sent = json(requests.first.body)
        sent["model"].should eq("models/gemini-2.5-flash")
        sent["ttl"].should eq("300s")
        sent["systemInstruction"].should eq(json(%({"parts": [{"text": "You are a careful analyst."}]})))
        sent["contents"][0]["parts"][0].should eq(json(%({"text": "A long stable prefix."})))
        sent["contents"][0]["parts"][1]["inline_data"]["mime_type"].should eq("image/png")
        cache.name.should eq("cachedContents/abc123")
        cache.model.should eq("gemini-2.5-flash")
        cache.provider.should eq("gemini")
        cache.tokens.should eq(7809)
        cache.expires_at.should eq(Time.utc(2026, 8, 11, 11, 0, 0))
      end
    end

    it "does not create a cache twice when the request fails" do
      GeminiSpec.with_server(FakeLLM.json(%({"error": {"message": "Overloaded"}}), status: 503)) do |provider, requests|
        expect_raises(CrystalLLM::Error, /Overloaded/) do
          provider.cache_content("Prefix.", model: GeminiSpec.model(MODEL))
        end
        requests.size.should eq(1)
      end
    end

    it "finds a cache by its id or its resource name" do
      GeminiSpec.with_server(FakeLLM.json(RESOURCE)) do |provider, requests|
        provider.find_cache("abc123").name.should eq("cachedContents/abc123")
        provider.find_cache("cachedContents/abc123").tokens.should eq(7809)

        requests.map { |request| {request.method, request.resource} }.should eq(
          [{"GET", "/v1beta/cachedContents/abc123"}, {"GET", "/v1beta/cachedContents/abc123"}])
      end
    end

    it "extends a cache with a ttl in seconds, as a span, or as a duration" do
      extended = RESOURCE.sub("11:00:00Z", "12:30:00Z")

      GeminiSpec.with_server(FakeLLM.json(extended)) do |provider, requests|
        cache = provider.extend_cache("abc123", ttl: 600_i64)
        provider.extend_cache("cachedContents/abc123", ttl: 2.hours)
        provider.extend_cache("abc123", ttl: "450s")

        cache.expires_at.should eq(Time.utc(2026, 8, 11, 12, 30, 0))
        requests.map { |request| {request.method, request.resource} }.uniq!.should eq(
          [{"PATCH", "/v1beta/cachedContents/abc123"}])
        requests.map { |request| json(request.body) }.should eq(
          [json(%({"ttl": "600s"})), json(%({"ttl": "7200s"})), json(%({"ttl": "450s"}))])
      end
    end

    it "deletes a cache" do
      GeminiSpec.with_server(FakeLLM.json("{}")) do |provider, requests|
        provider.delete_cache("abc123").should be_true

        requests.map { |request| {request.method, request.resource} }.should eq(
          [{"DELETE", "/v1beta/cachedContents/abc123"}])
      end
    end

    it "renews and deletes through the CachedContent it returned" do
      extended = RESOURCE.sub("11:00:00Z", "12:30:00Z")

      GeminiSpec.with_server(FakeLLM.json(RESOURCE), FakeLLM.json(extended), FakeLLM.json("{}")) do |provider, requests|
        cache = provider.find_cache("abc123")
        cache.renew(ttl: 90.minutes).should be(cache)
        cache.expires_at.should eq(Time.utc(2026, 8, 11, 12, 30, 0))
        cache.delete.should be(cache)

        requests.map { |request| {request.method, request.resource} }.should eq([
          {"GET", "/v1beta/cachedContents/abc123"},
          {"PATCH", "/v1beta/cachedContents/abc123"},
          {"DELETE", "/v1beta/cachedContents/abc123"},
        ])
        json(requests[1].body).should eq(json(%({"ttl": "5400s"})))
      end
    end
  end

  describe "Vertex AI overrides" do
    vertex = -> do
      config = CrystalLLM::Configuration.new
      config.vertexai_project_id = "test-project"
      config.vertexai_location = "global"
      provider = CrystalLLM::Providers::VertexAI.new(config)
      {CrystalLLM::Providers::VertexAI::Gemini.new(provider), provider.location_path}
    end

    it "scopes the collection to the configured project and location" do
      protocol, location_path = vertex.call
      protocol.caches_url.should eq("#{location_path}/cachedContents")
    end

    it "renders the model as a full Vertex resource path" do
      protocol, location_path = vertex.call
      protocol.render_cache_payload("Prefix.", model: MODEL, attachments: no_attachments)["model"]
        .should eq("#{location_path}/publishers/google/models/gemini-2.5-flash")
    end

    it "prefixes bare cache ids with the project path" do
      protocol, location_path = vertex.call
      protocol.cache_name("12345").should eq("#{location_path}/cachedContents/12345")
      protocol.cache_url("12345").should eq("#{location_path}/cachedContents/12345")
    end

    it "keeps full resource names unchanged" do
      protocol, _ = vertex.call
      name = "projects/p/locations/global/cachedContents/12345"

      protocol.cache_name(name).should eq(name)
    end
  end
end
