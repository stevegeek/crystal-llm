# ported from spec/ruby_llm/protocols/ollama/web_spec.rb @ ruby_llm 2.3.0
require "../../spec_helper"
require "../../support/stub_server"

describe CrystalLLM::Protocols::Ollama::Web do
  it "searches on ollama.com beside the cloud API base" do
    StubServer.with("ollama_cloud") do |context, stubs|
      stubs.on("POST", "/api/web_search",
        {results: [{title: "Ollama", url: "https://ollama.com/", content: "Cloud models are now available..."}]},
        json: {query: "what is ollama?", max_results: 3})

      search = context.search("what is ollama?", provider: :ollama_cloud, limit: 3)

      search.results.first.title.should eq("Ollama")
      search.results.first.url.should eq("https://ollama.com/")
      search.results.first.snippet.should eq("Cloud models are now available...")
      search.tokens.search_units.should be_nil
    end
  end

  it "fetches a page on ollama.com" do
    StubServer.with("ollama_cloud") do |context, stubs|
      stubs.on("POST", "/api/web_fetch",
        {title: "Ollama", links: ["https://ollama.com/"],
         content: "[Cloud models](https://ollama.com/blog/cloud-models) are now available in Ollama..."},
        json: {url: "ollama.com"})

      page = context.fetch("ollama.com", provider: :ollama_cloud)

      page.url.should eq("ollama.com")
      page.title.should eq("Ollama")
      page.model.should eq("web_fetch")
      page.raw.not_nil!["links"].should eq(["https://ollama.com/"])
      page.tokens.search_units.should be_nil
    end
  end

  it "reads the JSON ollama.com labels as HTML" do
    StubServer.with("ollama_cloud") do |context, stubs|
      result = {title: "Ruby Programming Language", url: "https://www.ruby-lang.org/en/",
                content: "Ruby Programming Language\n\nA Programmer's Best Friend"}
      stubs.on("POST", "/api/web_search", {results: [result]}.to_json, content_type: "text/html; charset=utf-8")

      search = context.search("ruby", provider: :ollama_cloud)

      search.results.first.title.should eq("Ruby Programming Language")
      search.results.first.url.should eq("https://www.ruby-lang.org/en/")
      search.raw.not_nil!.as_h?.should_not be_nil
    end
  end

  it "turns a body that is not JSON into an error" do
    StubServer.with("ollama_cloud") do |context, stubs|
      stubs.on("POST", "/api/web_fetch", "<html>maintenance</html>", content_type: "text/html")

      expect_raises(CrystalLLM::Error, "OllamaCloud returned a response that is not JSON") do
        context.fetch("https://www.ruby-lang.org/", provider: :ollama_cloud)
      end
    end
  end

  it "refuses filters only on search" do
    StubServer.with("ollama_cloud") do |context|
      protocol = CrystalLLM::Protocols::Ollama::Web.new(CrystalLLM::Providers::OllamaCloud.new(context.config))

      protocol.rejected_options("search").should eq(%w[domains recency])
      protocol.rejected_options("upload").should be_empty
    end
  end
end
