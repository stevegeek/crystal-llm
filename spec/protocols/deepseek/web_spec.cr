# ported from spec/ruby_llm/protocols/deepseek/web_spec.rb @ ruby_llm 2.3.0
require "../../spec_helper"
require "../../support/stub_server"

private RESULT = {rerank_score: 2.4, title: "DeepSeek V4 model released", url: "https://example.com/deepseek-v4",
                  snippet: "DeepSeek V4 is now available, with tool calling and long-context support.",
                  summary: "", content: "", date: nil, site_name: nil, site_icon: nil, authority: -1}

private ABOUT = "https://www.ruby-lang.org/en/about/"

# The protocol on a fixed day.
private class DatedDeepSeekWeb < CrystalLLM::Protocols::DeepSeek::Web
  private def today : Time
    Time.utc(2026, 12, 18)
  end
end

describe CrystalLLM::Protocols::DeepSeek::Web do
  it "expresses domains and recency as query operators" do
    StubServer.with("deepseek") do |context, stubs|
      stubs.on("POST", "/v1/tools/search", {results: [RESULT]}, json: {
        query: "DeepSeek site:github.com OR site:huggingface.co after:2026-11-18", count: 10,
      })

      search = DatedDeepSeekWeb.new(CrystalLLM::Providers::DeepSeek.new(context.config))
        .search("DeepSeek", limit: 10, domains: %w[github.com huggingface.co], recency: "month")

      search.results.first.title.should eq("DeepSeek V4 model released")
      search.results.first.published_on.should be_nil
      search.results.first.url.should eq("https://example.com/deepseek-v4")
      search.tokens.search_units.should eq(1)
    end
  end

  it "reads an RFC 3339 publication time as its date" do
    StubServer.with("deepseek") do |context, stubs|
      stubs.on("POST", "/v1/tools/search", {results: [RESULT.merge(date: "2025-04-24T08:00:00Z")]})

      context.search("DeepSeek", provider: :deepseek).results.first.published_on.should eq(Time.utc(2025, 4, 24))
    end
  end

  it "leaves an impossible publication date unknown" do
    StubServer.with("deepseek") do |context, stubs|
      stubs.on("POST", "/v1/tools/search", {results: [RESULT.merge(date: "2025-13-45T08:00:00Z")]})

      context.search("DeepSeek", provider: :deepseek).results.first.published_on.should be_nil
    end
  end

  it "bills nothing for a search without results" do
    StubServer.with("deepseek") do |context, stubs|
      stubs.on("POST", "/v1/tools/search", {results: [] of String})

      context.search("DeepSeek", provider: :deepseek).tokens.search_units.should eq(0)
    end
  end

  it "fetches a page as Markdown, billing only extracted content" do
    StubServer.with("deepseek") do |context, stubs|
      markdown = "# About Ruby\n\nWondering why Ruby is so popular?"
      stubs.on("POST", "/v1/tools/fetch", {title: "About Ruby | Ruby", content: markdown}, json: {url: ABOUT})

      page = context.fetch(ABOUT, provider: :deepseek)

      page.url.should eq(ABOUT)
      page.title.should eq("About Ruby | Ruby")
      page.markdown.should eq(markdown)
      page.model.should eq("fetch")
      page.tokens.search_units.should eq(1)
    end
  end

  it "names the page a provider option asked for" do
    StubServer.with("deepseek") do |context, stubs|
      stubs.on("POST", "/v1/tools/fetch", {title: "About Ruby | Ruby", content: "# About Ruby"}, json: {url: ABOUT})

      context.fetch("https://www.ruby-lang.org/", provider: :deepseek, provider_options: {url: ABOUT})
        .url.should eq(ABOUT)
    end
  end

  it "bills nothing for a page without content and keeps an empty title as none" do
    StubServer.with("deepseek") do |context, stubs|
      stubs.on("POST", "/v1/tools/fetch", {title: "", content: ""})

      page = context.fetch(ABOUT, provider: :deepseek)

      page.title.should be_nil
      page.tokens.search_units.should eq(0)
    end
  end
end
