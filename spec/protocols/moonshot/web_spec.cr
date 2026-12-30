# ported from spec/ruby_llm/protocols/moonshot/web_spec.rb @ ruby_llm 2.3.0
require "../../spec_helper"
require "../../support/stub_server"

private RESULT = {
  authority: "UK", date: "2026-11-18",
  icon: "https://kimi-web-img.kimi.ai/prod-data/icon-cache-img/www.ruby-lang.org", mime: "",
  site_name: "Ruby Programming Language",
  snippet: "Ruby 3.4.13 has been released. This release includes security fixes.",
  title: "Ruby 3.4.13 Released", url: "https://www.ruby-lang.org/en/news/2026/11/18/ruby-3-4-13-released/",
}

private NONE = {search_results: [] of String}

# The protocol on a fixed day.
private class DatedMoonshotWeb < CrystalLLM::Protocols::Moonshot::Web
  private def today : Time
    Time.utc(2026, 12, 18)
  end
end

describe CrystalLLM::Protocols::Moonshot::Web do
  it "searches through Web Search Basic without filters" do
    StubServer.with("moonshot") do |context, stubs|
      stubs.on("POST", "/v1/tools/search", {search_results: [RESULT, RESULT.merge(date: "")]},
        json: {text_query: "Ruby release", limit: 5})

      search = context.search("Ruby release", provider: :moonshot, limit: 5)

      search.model.should eq("search")
      search.results.first.title.should eq("Ruby 3.4.13 Released")
      search.results.first.published_on.should eq(Time.utc(2026, 11, 18))
      search.results.first.snippet.to_s.should start_with("Ruby 3.4.13 has been released.")
      search.results.last.published_on.should be_nil
      search.tokens.search_units.should eq(1)
    end
  end

  it "moves to Web Search Pro for site and date filters" do
    StubServer.with("moonshot") do |context, stubs|
      stubs.on("POST", "/v1/tools/search_pro", NONE,
        json: {text_query: "Kimi", sites: ["platform.kimi.ai"], time_window: {start: "2026-12-11"}})

      search = DatedMoonshotWeb.new(CrystalLLM::Providers::Moonshot.new(context.config))
        .search("Kimi", domains: ["platform.kimi.ai"], recency: "week")

      search.model.should eq("search_pro")
      search.tokens.search_units.should eq(0)
    end
  end

  it "moves to Web Search Pro for a site filter alone" do
    StubServer.with("moonshot") do |context, stubs|
      stubs.on("POST", "/v1/tools/search_pro", NONE, json: {text_query: "Kimi", sites: ["platform.kimi.ai"]})

      context.search("Kimi", provider: :moonshot, domains: "platform.kimi.ai").model.should eq("search_pro")
    end
  end

  it "names a fetched page by the requested address when the response leaves it out" do
    StubServer.with("moonshot") do |context, stubs|
      stubs.on("POST", "/v1/tools/fetch",
        {markdown: "# API Overview\n\nDocumentation entry of the Kimi API open platform.",
         title:    "API Overview - Kimi API Open Platform"})

      context.fetch("https://platform.kimi.ai/docs/api/overview", provider: :moonshot)
        .url.should eq("https://platform.kimi.ai/docs/api/overview")
    end
  end
end
