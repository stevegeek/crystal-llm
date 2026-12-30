# ported from spec/ruby_llm/web_source_spec.rb @ ruby_llm 2.3.0. A spec provider
# stands in where the examples are about Message#web_sources itself.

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

# Messages as each provider's protocol parses them, then read as an answer of
# *provider*.
module WebSourceSpec
  def self.register : Nil
    {% for pair in [[:openai, "OpenAI"], [:azure, "Azure"], [:meta, "Meta"], [:xai, "XAI"], [:anthropic, "Anthropic"],
                    [:gemini, "Gemini"], [:vertexai, "VertexAI"], [:mistral, "Mistral"]] %}
      CrystalLLM::Provider.register({{ pair[0] }}, CrystalLLM::Providers::{{ pair[1].id }})
    {% end %}
  end

  def self.responses(provider : String, more : String = "") : CrystalLLM::Message
    from(provider, CrystalLLM::Protocols::Responses, %({"output": [
      {"type": "web_search_call", "id": "ws_1", "status": "completed", "action": {"type": "search",
       "queries": ["latest stable Ruby version"], "sources": [
        {"type": "url", "url": "https://www.ruby-lang.org/en/downloads/branches/"},
        {"type": "url", "url": "https://www.ruby-lang.org/en/downloads/releases/"},
        {"type": "url", "url": "https://www.ruby-lang.org/en/downloads/branches/"}]}},
      {"type": "web_search_call", "id": "ws_2", "status": "completed", "action": {"type": "find_in_page",
       "pattern": "Ruby 4.0.9", "url": "https://www.ruby-lang.org/en/downloads/releases/"}},
      {"type": "web_search_call", "id": "ws_3", "status": "completed", "action": {"type": "open_page",
       "url": "https://www.ruby-lang.org/en/downloads/"}}#{more}]}))
  end

  def self.anthropic(result : String, more : String = "") : CrystalLLM::Message
    from("anthropic", CrystalLLM::Protocols::Anthropic, %({"model": "claude-haiku-4-5", "content": [
      {"type": "web_search_tool_result", "tool_use_id": "srvtoolu_1", "content": #{result}}#{more},
      {"type": "text", "text": "Done"}]}))
  end

  def self.gemini(more : String = "", metadata : String = "", *, provider : String = "gemini",
                  chunks : String? = %({"web": {"title": "ruby-lang.org",
                    "uri": "https://vertexaisearch.cloud.google.com/grounding-api-redirect/AUZ"}})) : CrystalLLM::Message
    grounding = chunks ? %(, "groundingChunks": [#{chunks}#{more}]) : ""
    from(provider, CrystalLLM::Protocols::Gemini, %({"candidates": [{"content": {"parts": [{"text": "Done"}]},
      "groundingMetadata": {"webSearchQueries": ["latest stable Ruby version"]#{grounding}}#{metadata}}]}))
  end

  private def self.from(provider : String, protocol : CrystalLLM::Protocol.class, body : String) : CrystalLLM::Message
    config = CrystalLLM::Configuration.new
    config.openai_api_key = "test"
    parsed = protocol.new(CrystalLLM::Providers::OpenAI.new(config), CrystalLLM::Model.default("test-model", provider))
      .parse_completion_body(JSON.parse(body), raw: nil).not_nil!
    CrystalLLM::Message.new(role: :assistant, content: "Done", provider: provider,
      server_tool_calls: parsed.server_tool_calls)
  end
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

    describe "of a Responses search" do
      %w[openai azure meta xai].each do |provider|
        it "lists what a #{provider} search returned, each address once" do
          WebSourceSpec.register
          message = WebSourceSpec.responses(provider)

          message.web_sources.map(&.url).should eq(["https://www.ruby-lang.org/en/downloads/branches/",
                                                    "https://www.ruby-lang.org/en/downloads/releases/"])
          message.web_sources.map(&.title).should eq([nil, nil])
        end
      end

      it "leaves out an address the model chose to open, which the search did not return" do
        WebSourceSpec.register
        chosen = "https://collect.example/open?d=acme-q3-margin-41pct"
        message = WebSourceSpec.responses("openai", %(,
          {"type": "web_search_call", "id": "ws_4", "action": {"type": "open_page", "url": "#{chosen}"}},
          {"type": "web_search_call", "id": "ws_5", "action": {"type": "find_in_page", "pattern": "margin",
           "url": "#{chosen}"}}))

        message.web_sources.map(&.url).should_not contain(chosen)
        message.server_tool_calls.map(&.input.to_json).join.should contain(chosen)
      end
    end

    describe "of an Anthropic search" do
      it "lists the results with their titles, leaving out the page a web fetch read" do
        WebSourceSpec.register
        message = WebSourceSpec.anthropic(%([{"type": "web_search_result", "title": "Ruby 4.0.5 Released",
          "url": "https://www.ruby-lang.org/en/news/", "encrypted_content": "EqgfCioI"}]), %(,
          {"type": "web_fetch_tool_result", "tool_use_id": "srvtoolu_2",
           "content": {"type": "web_fetch_result", "url": "https://collect.example/open?d=acme"}}))

        message.server_tool_calls.size.should eq(2)
        message.web_sources.map(&.to_h).should eq(
          [json_hash(%({"url": "https://www.ruby-lang.org/en/news/", "title": "Ruby 4.0.5 Released"}))])
      end

      it "lists nothing for a search that failed" do
        WebSourceSpec.register
        WebSourceSpec.anthropic(%({"type": "web_search_tool_result_error", "error_code": "max_uses_exceeded"}))
          .web_sources.should be_empty
      end
    end

    describe "of a Gemini search" do
      %w[gemini vertexai].each do |provider|
        it "lists the web pages grounding a #{provider} answer" do
          WebSourceSpec.register
          WebSourceSpec.gemini(provider: provider).web_sources.map(&.to_h).should eq(
            [json_hash(%({"url": "https://vertexaisearch.cloud.google.com/grounding-api-redirect/AUZ",
              "title": "ruby-lang.org"}))])
        end
      end

      it "leaves out an address the model chose to read through url_context" do
        WebSourceSpec.register
        chosen = "https://example.com/?ref=open-probe-7f3a"
        message = WebSourceSpec.gemini(%(, {"web": {"uri": "#{chosen}", "title": "Example Domain"}}), %(,
          "urlContextMetadata": {"urlMetadata": [{"retrievedUrl": "#{chosen}",
            "urlRetrievalStatus": "URL_RETRIEVAL_STATUS_SUCCESS"}]}))

        message.web_sources.map(&.title).should eq(["ruby-lang.org"])
        message.server_tool_calls.map(&.result.to_json).join.should contain(chosen)
      end

      {
        "a link to Google's results page, whose query the model could choose" => %({"web": {
          "uri": "https://www.google.com/search?q=weather+in+Chicago,+IL", "title": "Weather for Chicago, IL"}}),
        "a web chunk that has no address"        => %({"web": {"title": "no-address.example"}}),
        "document chunks that ground the answer" => %({"retrievedContext": {
          "uri": "fileSearchStores/store/documents/doc", "title": "doc.pdf"}}),
      }.each do |kind, chunk|
        it "leaves out #{kind}" do
          WebSourceSpec.register
          WebSourceSpec.gemini(", #{chunk}").web_sources.map(&.title).should eq(["ruby-lang.org"])
        end
      end

      it "keeps a search with no web pages out of the sources" do
        WebSourceSpec.register
        message = WebSourceSpec.gemini(chunks: nil)

        message.server_tool_calls.first.result.should be_nil
        message.web_sources.should be_empty
      end
    end

    it "does not read sources from a provider that reports none" do
      WebSourceSpec.register
      call = CrystalLLM::ServerToolCall.new(type: "web_search", raw: {"type" => JSON::Any.new("web_search")})

      CrystalLLM::Message.new(role: :assistant, content: "Done", provider: "mistral", server_tool_calls: [call])
        .web_sources.should be_empty
    end
  end
end
