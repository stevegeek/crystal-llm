# ported from spec/ruby_llm/web_source_spec.rb @ ruby_llm 2.3.0. The examples that read each
# provider's payloads return with the protocols; a spec provider stands in.

require "./spec_helper"

# A provider that reads web sources off a message's server tool calls, the
# way a provider's protocols do.
class SpecSearchProvider < CrystalLLM::Provider
  def self.web_sources(message : CrystalLLM::Message) : Array(CrystalLLM::WebSource)
    message.server_tool_calls.compact_map do |call|
      url = call.raw["url"]?.try(&.as_s?)
      CrystalLLM::WebSource.new(url: url, title: call.raw["title"]?.try(&.as_s?)) if url
    end
  end
end

private def search_call(url : String, title : String? = nil) : CrystalLLM::ServerToolCall
  raw = {"url" => JSON::Any.new(url), "title" => JSON::Any.new(title)}
  CrystalLLM::ServerToolCall.new(type: "web_search_call", raw: raw)
end

describe CrystalLLM::WebSource do
  it "holds an address and a title" do
    source = CrystalLLM::WebSource.new(url: "https://example.com/news", title: "News")

    source.url.should eq("https://example.com/news")
    source.title.should eq("News")
    source.to_h.should eq(json_hash(%({"url": "https://example.com/news", "title": "News"})))
    source.inspect.should eq(%(#<CrystalLLM::WebSource url: "https://example.com/news", title: "News">))
  end

  it "omits a missing title from to_h" do
    CrystalLLM::WebSource.new(url: "https://example.com").to_h.should eq(json_hash(%({"url": "https://example.com"})))
  end

  describe "Message#web_sources" do
    before_each { CrystalLLM::Provider.register :spec_search, SpecSearchProvider }

    it "lists what the provider's search returned, each address once" do
      calls = [search_call("https://example.com/a", "A"), search_call("https://example.com/b"),
               search_call("https://example.com/a", "A again")]
      message = CrystalLLM::Message.new(role: :assistant, content: "Done", provider: :spec_search,
        server_tool_calls: calls)

      message.web_sources.map(&.url).should eq(["https://example.com/a", "https://example.com/b"])
      message.web_sources.first.title.should eq("A")
    end

    it "answers the same after a round trip" do
      message = CrystalLLM::Message.new(role: :assistant, content: "Done", provider: :spec_search,
        server_tool_calls: [search_call("https://example.com/a")])
      restored = CrystalLLM::Message.new(JSON.parse(message.to_h.to_json).as_h)

      restored.web_sources.map(&.url).should eq(["https://example.com/a"])
    end

    it "is empty without server tool calls, a provider, or a known provider" do
      calls = [search_call("https://example.com/a")]

      CrystalLLM::Message.new(role: :assistant, content: "Done", provider: :spec_search).web_sources.should be_empty
      CrystalLLM::Message.new(role: :assistant, content: "Done", server_tool_calls: calls).web_sources.should be_empty
      CrystalLLM::Message.new(role: :assistant, content: "Done", provider: "nowhere", server_tool_calls: calls)
        .web_sources.should be_empty
    end
  end
end
