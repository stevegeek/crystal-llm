# ported from spec/ruby_llm/protocols/zai/web_spec.rb @ ruby_llm 2.3.0
require "../../spec_helper"
require "../../support/stub_server"

private RESULT = {
  content: "1. China's outward direct investment from January to April reached $57.54 billion.",
  icon: "https://sfile.chatglm.cn/searchImage/sohu_icon_new.jpg",
  link: "https://www.sohu.com/a/897879632_121123890", media: "Sohu", publish_date: "2025-05-23", refer: "ref_1",
  title: "Financial Morning Briefing for May 23, 2025",
}

private ABOUT = "https://www.ruby-lang.org/en/about/"

private def search_response(*results)
  {created: 1_748_261_757, id: "20250526201557dda85ca6801b467b", request_id: "20250526201557dda85ca6801b467b",
   search_result: results}
end

private def reader_response(reader_result)
  {id: "task-1", created: 1_797_614_746, request_id: "r-1", reader_result: reader_result}
end

describe CrystalLLM::Protocols::ZAI::Web do
  it "searches with the search-prime engine and the shared filters" do
    StubServer.with("zai") do |context, stubs|
      stubs.on("POST", "/api/paas/v4/web_search", search_response(RESULT), json: {
        search_engine: "search-prime", search_query: "search economic events", count: 15,
        search_recency_filter: "oneYear",
      })

      search = context.search("search economic events", provider: :zai, limit: 15, recency: :year)

      search.model.should eq("search-prime")
      search.results.first.url.should eq("https://www.sohu.com/a/897879632_121123890")
      search.results.first.title.should eq("Financial Morning Briefing for May 23, 2025")
      search.results.first.published_on.should eq(Time.utc(2025, 5, 23))
      search.tokens.search_units.should eq(1)
    end
  end

  it "reads the month-name dates the live API returns" do
    StubServer.with("zai") do |context, stubs|
      stubs.on("POST", "/api/paas/v4/web_search",
        search_response(RESULT.merge(publish_date: "Dec 16, 2026"), RESULT.merge(publish_date: "")))

      context.search("ruby", provider: :zai).results.map(&.published_on).should eq([Time.utc(2026, 12, 16), nil])
    end
  end

  it "refuses a domain filter, which the search ignores" do
    StubServer.with("zai") do |context|
      expect_raises(ArgumentError, /does not accept domains/) do
        context.search("ruby", provider: :zai, domains: "ruby-lang.org")
      end
    end
  end

  it "reads a page through the web reader, leaving its unpublished price unknown" do
    StubServer.with("zai") do |context, stubs|
      stubs.on("POST", "/api/paas/v4/reader", reader_response({
        content:     "Wondering why Ruby is so popular? Its fans call it a beautiful, artful\nlanguage.",
        description: "Wondering why Ruby is so popular?", title: "About Ruby | Ruby", url: ABOUT,
      }), json: {url: ABOUT})

      page = context.fetch(ABOUT, provider: :zai)

      page.title.should eq("About Ruby | Ruby")
      page.markdown.to_s.should start_with("Wondering why Ruby")
      page.model.should eq("reader")
      page.tokens.search_units.should be_nil
    end
  end

  it "refuses domains only on search, and leaves an impossible date unknown" do
    StubServer.with("zai") do |context, stubs|
      protocol = CrystalLLM::Protocols::ZAI::Web.new(CrystalLLM::Providers::ZAI.new(context.config))
      stubs.on("POST", "/api/paas/v4/web_search", search_response(RESULT.merge(publish_date: "Feb 30, 2026")))

      protocol.rejected_options("upload").should be_empty
      context.search("ruby", provider: :zai).results.first.published_on.should be_nil
    end
  end

  it "names a page by the requested address when the reader leaves it out" do
    StubServer.with("zai") do |context, stubs|
      stubs.on("POST", "/api/paas/v4/reader",
        reader_response({content: "Wondering why Ruby is so popular?", title: "About Ruby | Ruby"}))

      context.fetch(ABOUT, provider: :zai).url.should eq(ABOUT)
    end
  end
end
