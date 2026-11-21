# Crystal-only: the `tool_search` tool (Tools::Search) on its own.

require "../spec_helper"

module SearchSpec
  # A deferred tool as the search sees one: a name, a description, and one
  # parameter.
  class Found < CrystalLLM::Tool
    parameter :query, description: "What to look for"

    def initialize(@name : String, @description : String)
    end

    def name : String
      @name
    end

    def description : String?
      @description
    end

    def execute(query : String)
      query
    end
  end

  def self.tools : Hash(String, CrystalLLM::Tool)
    [Found.new("newsletter_send", "Sends a mailing"), Found.new("news_search", "Finds articles"),
     Found.new("clip_save", "Saves a clip from the news"), Found.new("stock_price", "Looks up a ticker")]
      .to_h { |found| {found.name, found.as(CrystalLLM::Tool)} }
  end

  def self.search(tools : Hash(String, CrystalLLM::Tool) = self.tools) : CrystalLLM::Tools::Search
    CrystalLLM::Tools::Search.new(-> { tools })
  end
end

private def loaded(result : CrystalLLM::ToolResult) : Array(String)
  result.as(JSON::Any)["loaded"].as_a.map(&.as_s)
end

describe CrystalLLM::Tools::Search do
  it "is the tool_search tool, whose results always go to the model whole" do
    search = SearchSpec.search

    CrystalLLM::Tools::Search.tool_name.should eq("tool_search")
    search.name.should eq("tool_search")
    search.inline_limit.should be_false
    search.description.not_nil!.should contain("Pass select:name,other_name to load tools by name.")
    search.description.not_nil!.should end_with(
      "Tools you can load: newsletter_send, news_search, clip_save, stock_price.")
  end

  it "loads every tool named with select:, whatever the limit" do
    result = SearchSpec.search.call(query: "select:news_search,clip_save,stock_price", limit: 2)

    loaded(result).should eq(%w[news_search clip_save stock_price])
    result.as(JSON::Any).as_h.has_key?("not_loaded").should be_false
  end

  it "ranks a word of the name over part of it, and that over the description" do
    loaded(SearchSpec.search.call(query: "news")).should eq(%w[news_search newsletter_send clip_save])
  end

  it "matches parameter names" do
    loaded(SearchSpec.search.call(query: "query", limit: 1)).should eq(%w[newsletter_send])
  end

  it "loads at most the limit, between 1 and 20" do
    loaded(SearchSpec.search.call(query: "news", limit: 0)).size.should eq(1)
    loaded(SearchSpec.search.call(query: "query", limit: 50)).size.should eq(4)
    loaded(SearchSpec.search.call(query: "query", limit: "2")).size.should eq(2)
  end

  it "finds and loads namespaced tools by their qualified names" do
    tools = SearchSpec.tools
    tools["crm_news_search"] = SearchSpec::Found.new("news_search", "Finds customer notes")
    search = SearchSpec.search(tools)

    loaded(search.call(query: "crm")).should eq(%w[crm_news_search])
    search.call(query: "select:crm_news_search").as(JSON::Any)["tools"].should eq(
      JSON.parse(%([{"name": "crm_news_search", "description": "Finds customer notes"}])))
  end

  it "takes only a query and a limit" do
    schema = SearchSpec.search.parameters_schema.not_nil!

    schema["required"].should eq(%w[query])
    schema["additionalProperties"].should eq(false)
    schema["properties"].as_h.keys.should eq(%w[query limit])
    schema["properties"]["limit"]["default"].should eq(5)
    SearchSpec.search.call(query: "news", page: 2)
      .should eq(JSON.parse(%({"error": "Invalid tool arguments: unknown keyword: page"})))
  end

  it "shortens long descriptions in its result" do
    tools = SearchSpec.tools
    tools["news_search"] = SearchSpec::Found.new("news_search", "#{"a" * 199}b")
    tools["clip_save"] = SearchSpec::Found.new("clip_save", "c" * 201)

    found = SearchSpec.search(tools).call(query: "select:news_search,clip_save").as(JSON::Any)["tools"].as_a
    described = found.to_h { |tool| {tool["name"].as_s, tool["description"].as_s} }

    described["news_search"].should eq("#{"a" * 199}b")
    described["clip_save"].should eq("#{"c" * 197}...")
  end

  it "reports the names it could not load when select: matches nothing" do
    result = SearchSpec.search.call(query: "select:news_search, missing ,,missing").as(JSON::Any)

    result["loaded"].should eq(%w[news_search])
    result["not_loaded"].should eq(%w[missing])

    nothing = SearchSpec.search.call(query: "select:missing").as(JSON::Any)
    nothing["loaded"].as_a.should be_empty
    nothing["not_loaded"].should eq(%w[missing])
  end

  it "says which tools there are when nothing matches" do
    result = SearchSpec.search.call(query: "zebra").as(JSON::Any)

    result["loaded"].as_a.should be_empty
    result["error"].should eq(
      "No tools match zebra. Tools you can load: newsletter_send, news_search, clip_save, stock_price")
  end

  it "reads a query that is not text as text" do
    SearchSpec.search.call(query: 42).as(JSON::Any)["error"].as_s.should start_with("No tools match 42.")
  end

  it "asks for the tools each time it searches" do
    tools = SearchSpec.tools
    search = SearchSpec.search(tools)
    tools["weather_lookup"] = SearchSpec::Found.new("weather_lookup", "Looks up the weather")

    loaded(search.call(query: "weather")).should eq(%w[weather_lookup])
  end

  describe ".loaded_names" do
    it "reads the names a search result loaded" do
      CrystalLLM::Tools::Search.loaded_names(%({"loaded": ["news_search", 7]})).should eq(%w[news_search 7])
    end

    it "loads nothing for a search result it cannot read" do
      CrystalLLM::Tools::Search.loaded_names(nil).should be_empty
      CrystalLLM::Tools::Search.loaded_names("no tools").should be_empty
      CrystalLLM::Tools::Search.loaded_names("{broken").should be_empty
      CrystalLLM::Tools::Search.loaded_names(%({"loaded": "news_search"})).should be_empty
      CrystalLLM::Tools::Search.loaded_names(%({"error": "nope"})).should be_empty
    end
  end
end
