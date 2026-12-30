# ported from spec/ruby_llm/web_search_spec.rb @ ruby_llm 2.3.0
#
# A local server answers the requests webmock stubs upstream, and replays
# the cassettes of the live searches.
require "./spec_helper"
require "./support/live_cassette"

private class WebSearchSpecOwner
  include CrystalLLM::Accounting::Usage::Owner
end

private BODY = {
  id:      "search-1",
  results: [{last_updated: "2026-12-08", title: "Ruby Releases",
             url: "http://www.ruby-lang.org/en/downloads/releases/",
             snippet: "Ruby Releases | Ruby\n### Install\nRecent News (RSS)"},
            {last_updated: "2026-12-09", title: "Recent News | Ruby", url: "https://www.ruby-lang.org/en/news/",
             snippet: "Recent News | Ruby\n### News\nRecent News (RSS)"}],
}

private NO_RESULTS = {results: [] of String}

# Prices Perplexity's web search at 0.005 dollars.
private def price_web_search : Nil
  CrystalLLM.config.price("web", provider: :perplexity, search_units: {standard: {input_per_million: 5000}})
end

describe CrystalLLM::WebSearch do
  describe ".search" do
    it "returns the ranked pages as web sources" do
      StubServer.with("perplexity") do |context, stubs|
        stubs.on("POST", "/search", BODY)

        search = context.search("ruby releases", provider: :perplexity)

        search.results.map(&.title).should eq(["Ruby Releases", "Recent News | Ruby"])
        first = search.results.first
        first.url.should eq("http://www.ruby-lang.org/en/downloads/releases/")
        first.snippet.should eq("Ruby Releases | Ruby\n### Install\nRecent News (RSS)")
        first.published_on.should be_nil
        JSON.parse(first.to_h.to_json).should eq(JSON.parse({
          url:     "http://www.ruby-lang.org/en/downloads/releases/",
          title:   "Ruby Releases",
          snippet: "Ruby Releases | Ruby\n### Install\nRecent News (RSS)",
        }.to_json))
        search.model.should eq("web")
        search.raw.not_nil!["id"].should eq("search-1")
        search.inspect.should contain("results: 2")
      end
    end

    it "asks for a provider when none is given or configured" do
      message = "Pass provider: or set config.default_search_provider to search the web"

      CrystalLLM.config.default_search_provider.should be_nil
      expect_raises(CrystalLLM::ConfigurationError, message) { CrystalLLM.search("ruby") }
      expect_raises(CrystalLLM::ConfigurationError, message) { CrystalLLM.context.search("ruby") }
    end

    it "searches through the configured default provider" do
      StubServer.run do |stubs|
        StubServer.configure("perplexity", stubs.base)
        CrystalLLM.config.default_search_provider = "perplexity"
        request = stubs.on("POST", "/search", BODY)

        CrystalLLM.search("ruby releases").results.size.should eq(2)
        request.count.should eq(1)
      end
    end

    it "prefers an explicit provider over the configured default" do
      StubServer.run do |stubs|
        StubServer.configure("perplexity", stubs.base)
        StubServer.configure("ollama_cloud", stubs.base)
        CrystalLLM.config.default_search_provider = :perplexity
        request = stubs.on("POST", "/api/web_search", NO_RESULTS)

        CrystalLLM.search("ruby", provider: :ollama_cloud)

        request.count.should eq(1)
      end
    end

    it "uses a context's default provider" do
      StubServer.with("ollama_cloud") do |context, stubs|
        context.config.default_search_provider = "ollama_cloud"
        request = stubs.on("POST", "/api/web_search", NO_RESULTS)

        context.search("ruby")

        request.count.should eq(1)
      end
    end

    it "asks for a provider when the default is cleared" do
      CrystalLLM.config.default_search_provider = :perplexity
      context = CrystalLLM.context { |config| config.default_search_provider = nil }

      expect_raises(CrystalLLM::ConfigurationError, /Pass provider: or set config.default_search_provider/) do
        context.search("ruby")
      end
    end

    it "records one billed search unit under the search resource, priced when configured" do
      price_web_search
      StubServer.with("perplexity") do |context, stubs|
        instrumenter = CaptureInstrumenter.new
        context.config.instrumenter = instrumenter
        stubs.on("POST", "/search", BODY)

        owner = WebSearchSpecOwner.new
        search = context.search("ruby releases", provider: :perplexity, owner: owner)

        search.tokens.search_units.should eq(1)
        search.cost.total.not_nil!.should be_close(0.005, 1e-9)
        usage = instrumenter.events.find! { |(name, _)| name == "usage.crystal_llm" }[1]
        usage["operation"].should eq("search")
        usage["provider"].should eq("perplexity")
        usage["model"].should eq("web")
        usage["status"].should eq("succeeded")
        usage["owner"].should eq(owner)
        event = instrumenter.events.find! { |(name, _)| name == "search.crystal_llm" }[1]
        event["query"].should eq("ruby releases")
        event["response_model"].should eq("web")
      end
    end

    it "reports the whole ledger after a retry, leaving the cost unknown when an attempt may have billed" do
      price_web_search
      StubServer.with("perplexity") do |context, stubs|
        context.config.max_retries = 1
        context.config.retry_interval = 0.0
        stubs.in_turn("POST", "/search", [StubServer.reply(status: 502), StubServer.reply(BODY)])

        search = context.search("ruby releases", provider: :perplexity)

        search.crystal_llm_usage_entries.map(&.status).should eq(%w[failed succeeded])
        search.tokens.search_units.should eq(1)
        search.cost.total.should be_nil
      end
    end

    it "leaves the cost unknown without a configured price" do
      StubServer.with("perplexity") do |context, stubs|
        stubs.on("POST", "/search", BODY)

        search = context.search("ruby releases", provider: :perplexity)

        search.tokens.search_units.should eq(1)
        search.cost.total.should be_nil
      end
    end

    it "rejects an empty query and an unknown recency before any request" do
      expect_raises(ArgumentError, /nonempty query/) { CrystalLLM.search(" ", provider: :perplexity) }
      expect_raises(ArgumentError, /recency must be one of day, week, month, year/) do
        CrystalLLM.search("ruby", provider: :perplexity, recency: :decade)
      end
    end

    it "names an unknown provider" do
      expect_raises(CrystalLLM::Error, /nope/) { CrystalLLM.search("ruby", provider: :nope) }
    end

    it "raises clearly for providers without a search API" do
      StubServer.with("anthropic") do |context|
        expect_raises(CrystalLLM::Error, "Anthropic doesn't support web search") do
          context.search("ruby", provider: :anthropic)
        end
      end
      StubServer.with("bedrock") do |context|
        expect_raises(CrystalLLM::Error, "Bedrock doesn't support web search") do
          context.search("ruby", provider: :bedrock)
        end
      end
    end

    it "needs no model, while Bedrock still needs one for everything but guardrails" do
      CrystalLLM::Providers::Bedrock.model_required?(operation: "search").should be_false
      CrystalLLM::Providers::Bedrock.model_required?(operation: "moderate").should be_false
      CrystalLLM::Providers::Bedrock.model_required?(operation: "rerank").should be_true
    end

    it "refuses filters a provider cannot express rather than dropping them" do
      StubServer.with("ollama_cloud") do |context|
        expect_raises(ArgumentError, /does not accept domains/) do
          context.search("ruby", provider: :ollama_cloud, domains: "ruby-lang.org")
        end
      end
    end

    it "treats an empty domain list as no filter" do
      StubServer.with("ollama_cloud") do |context, stubs|
        request = stubs.on("POST", "/api/web_search", NO_RESULTS, json: {query: "ruby"})

        context.search("ruby", provider: :ollama_cloud, domains: [] of String)

        request.count.should eq(1)
      end
    end
  end

  describe "live searches" do
    %w[perplexity deepseek moonshot zai ollama_cloud].each do |provider|
      it "returns ranked pages from #{provider}" do
        LiveCassette.with("websearch_live_searches_returns_ranked_pages_from_#{provider}", provider) do |context|
          search = context.search("Ruby programming language official site", provider: provider, limit: 3)

          search.results.should_not be_empty
          search.results.size.should be <= 3
          search.results.all?(&.url.starts_with?("http")).should be_true
          search.results.first.title.should be_a(String)
          search.results.first.snippet.should be_a(String)
        end
      end
    end

    %w[perplexity deepseek moonshot].each do |provider|
      it "keeps #{provider} results to the requested domain" do
        LiveCassette.with("websearch_live_searches_keeps_#{provider}_results_to_the_requested_domain",
          provider) do |context|
          search = context.search("Ruby release", provider: provider, limit: 3, domains: ["ruby-lang.org"],
            recency: :year)

          search.results.should_not be_empty
          search.results.all? { |result| URI.parse(result.url).host.to_s.ends_with?("ruby-lang.org") }.should be_true
        end
      end
    end
  end
end
