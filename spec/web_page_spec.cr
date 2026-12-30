# ported from spec/ruby_llm/web_page_spec.rb @ ruby_llm 2.3.0
#
# A local server answers the requests webmock stubs upstream, and replays
# the cassettes of the live fetches.
require "./spec_helper"
require "./support/live_cassette"

private URL  = "https://platform.kimi.ai/docs/api/overview"
private BODY = {url: URL, markdown: "# API Overview\n\nDocumentation entry of the Kimi API open platform.",
                title: "API Overview - Kimi API Open Platform"}

describe CrystalLLM::WebPage do
  describe ".fetch" do
    it "returns the page text the provider read" do
      StubServer.with("moonshot") do |context, stubs|
        request = stubs.on("POST", "/v1/tools/fetch", BODY)

        page = context.fetch(URL, provider: :moonshot)

        request.body.should eq(JSON.parse({url: URL}.to_json))
        page.url.should eq(URL)
        page.title.should eq("API Overview - Kimi API Open Platform")
        page.model.should eq("fetch")
        page.markdown.should eq("# API Overview\n\nDocumentation entry of the Kimi API open platform.")
        page.tokens.search_units.should eq(1)
        page.inspect.should contain(%(model: "fetch"))
        request.count.should eq(1)
      end
    end

    it "asks for a provider when none is given or configured" do
      message = "Pass provider: or set config.default_fetch_provider to fetch a page"

      CrystalLLM.config.default_fetch_provider.should be_nil
      expect_raises(CrystalLLM::ConfigurationError, message) { CrystalLLM.fetch(URL) }
      expect_raises(CrystalLLM::ConfigurationError, message) { CrystalLLM.context.fetch(URL) }
    end

    it "reads through the configured default provider" do
      StubServer.run do |stubs|
        StubServer.configure("deepseek", stubs.base)
        CrystalLLM.config.default_fetch_provider = "deepseek"
        request = stubs.on("POST", "/v1/tools/fetch", BODY)

        CrystalLLM.fetch(URL)

        CrystalLLM.config.default_fetch_provider.should eq("deepseek")
        request.requests.first.headers["Host"].should eq(URI.parse(stubs.base).authority)
        request.count.should eq(1)
      end
    end

    it "prefers an explicit provider over the default, of the configuration or a context" do
      StubServer.run do |stubs|
        context = CrystalLLM.context do |config|
          %w[moonshot deepseek].each { |provider| StubServer.configure(provider, stubs.base, config) }
          config.deepseek_api_base = "#{stubs.base}/deepseek"
          config.default_fetch_provider = :moonshot
        end
        moonshot = stubs.on("POST", "/v1/tools/fetch", BODY)
        deepseek = stubs.on("POST", "/deepseek/v1/tools/fetch", BODY)

        context.fetch(URL)
        context.fetch(URL, provider: :deepseek)

        {moonshot.count, deepseek.count}.should eq({1, 1})
      end
    end

    it "asks for a provider when the default is cleared" do
      CrystalLLM.config.default_fetch_provider = :deepseek
      context = CrystalLLM.context { |config| config.default_fetch_provider = nil }

      expect_raises(CrystalLLM::ConfigurationError, /Pass provider: or set config.default_fetch_provider/) do
        context.fetch(URL)
      end
    end

    it "records the fetch on the usage ledger" do
      StubServer.with("moonshot") do |context, stubs|
        instrumenter = CaptureInstrumenter.new
        context.config.instrumenter = instrumenter
        stubs.on("POST", "/v1/tools/fetch", BODY)

        context.fetch(URI.parse(URL), provider: :moonshot)

        usage = instrumenter.events.find! { |(name, _)| name == "usage.crystal_llm" }[1]
        usage["operation"].should eq("fetch")
        usage["provider"].should eq("moonshot")
        usage["model"].should eq("fetch")
        usage["status"].should eq("succeeded")
      end
    end

    it "rejects an empty address before any request" do
      expect_raises(ArgumentError, /requires a URL/) { CrystalLLM.fetch("", provider: :moonshot) }
    end

    it "names an unknown provider" do
      expect_raises(CrystalLLM::Error, /nope/) { CrystalLLM.fetch(URL, provider: :nope) }
    end

    it "raises clearly for providers that cannot fetch pages" do
      StubServer.with("perplexity") do |context|
        expect_raises(CrystalLLM::Error, "Perplexity doesn't support web page fetching") do
          context.fetch(URL, provider: :perplexity)
        end
      end
    end
  end

  describe "live fetches" do
    %w[deepseek moonshot zai ollama_cloud].each do |provider|
      it "reads a page through #{provider}" do
        LiveCassette.with("webpage_live_fetches_reads_a_page_through_#{provider}", provider) do |context|
          page = context.fetch("https://www.ruby-lang.org/en/about/", provider: provider)

          page.markdown.to_s.should contain("Ruby")
          page.url.should start_with("https://www.ruby-lang.org/")
        end
      end
    end
  end
end
