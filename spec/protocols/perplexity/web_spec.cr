# ported from spec/ruby_llm/protocols/perplexity/web_spec.rb @ ruby_llm 2.3.0
require "../../spec_helper"
require "../../support/stub_server"

private NONE = {id: "search-1", results: [] of String}

describe CrystalLLM::Protocols::Perplexity::Web do
  it "sends the shared filters in the Search API vocabulary" do
    StubServer.with("perplexity") do |context, stubs|
      request = stubs.on("POST", "/search", NONE, json: {
        query: "ruby", max_results: 5, search_domain_filter: ["ruby-lang.org"], search_recency_filter: "month",
      })

      context.search("ruby", provider: :perplexity, limit: 5, domains: "ruby-lang.org", recency: :month)

      request.count.should eq(1)
    end
  end

  it "records Fast Search under its own search type" do
    StubServer.with("perplexity") do |context, stubs|
      stubs.on("POST", "/search", NONE, json: {query: "ruby", search_type: "fast"})

      context.search("ruby", provider: :perplexity, provider_options: {"search_type" => "fast"}).model
        .should eq("fast")
    end
  end
end
