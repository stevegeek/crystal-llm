# ported from spec/ruby_llm/chat_client_tool_search_spec.rb @ ruby_llm 2.3.0
# The live xAI example runs against a local server that answers with the
# responses upstream recorded for it.

require "./spec_helper"
require "./support/chat_helpers"
require "./support/recorded_chat"

module ChatClientToolSearchSpec
  class CurrentTime < CrystalLLM::Tool
    description "Returns the current time"

    def self.tool_name : String
      "current_time"
    end

    def execute
      "12:00"
    end
  end

  class WeatherLookup < CrystalLLM::Tool
    description "Looks up the current weather for a city"
    parameter :city, description: "City name"

    def self.tool_name : String
      "weather_lookup"
    end

    def execute(city : String)
      "Sunny in #{city}"
    end
  end

  class StockPrice < CrystalLLM::Tool
    description "Looks up the current price of a stock ticker"
    parameter :ticker, description: "Ticker symbol"

    def self.tool_name : String
      "stock_price"
    end

    def execute(ticker : String)
      "#{ticker} is at 100"
    end
  end

  class NewsSearch < CrystalLLM::Tool
    description "Searches recent news articles"
    parameter :topic, description: "What the news is about"

    def self.tool_name : String
      "news_search"
    end

    def execute(topic : String)
      "No news about #{topic}"
    end
  end

  class BondPrice < StockPrice
    def self.tool_name : String
      "bond_price"
    end
  end

  class CustomerLookup < CrystalLLM::Tool
    namespace "crm"
    description "Finds a customer by email"

    def self.tool_name : String
      "customer_lookup"
    end

    def execute
      "Ada"
    end
  end

  # A tool the search finds, named at run time.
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

  # A chat on Gemini, which has no tool search of its own.
  def self.plain_chat : CrystalLLM::Chat
    CrystalLLM::Provider.register(:gemini, CrystalLLM::Providers::Gemini)
    CrystalLLM.config.gemini_api_key = "test"
    CrystalLLM.chat(model: "gemini-2.5-flash", provider: :gemini)
  end

  # What Mistral answers with *message*.
  def self.mistral_answer(**message) : String
    {id: "c", model: "mistral-small-latest", choices: [{index: 0, message: {role: "assistant"}.merge(message)}],
     usage: {prompt_tokens: 1, completion_tokens: 1}}.to_json
  end

  def self.mistral_call(name : String, arguments) : String
    mistral_answer(tool_calls: [{id: "call_#{name}", type: "function",
                                 function: {name: name, arguments: arguments.to_json}}])
  end

  # A chat on xAI, pointed at *base* when given.
  def self.grok(base : String? = nil) : CrystalLLM::Chat
    CrystalLLM::Provider.register(:xai, CrystalLLM::Providers::XAI)
    CrystalLLM.config.xai_api_key = "test-key"
    CrystalLLM.config.xai_api_base = base.try { |url| "#{url}/v1" }
    CrystalLLM.config.max_retries = 0
    CrystalLLM.chat(model: "grok-4-1-fast-non-reasoning", provider: :xai)
  end

  def self.chat : CrystalLLM::Chat
    plain_chat.with_tools(CurrentTime).with_tools(WeatherLookup, StockPrice, NewsSearch, defer: true)
  end

  def self.declared(chat : CrystalLLM::Chat) : Array(String)
    chat.render["tools"].as_a.flat_map(&.["functionDeclarations"].as_a).map(&.["name"].as_s)
  end

  def self.search(chat : CrystalLLM::Chat, query : String) : JSON::Any
    chat.tools["tool_search"].call(query: query).as(JSON::Any)
  end

  def self.searched(chat : CrystalLLM::Chat, query : String, id : String = "search_1") : Nil
    call = CrystalLLM::ToolCall.new(id: id, name: "tool_search", arguments: {"query" => JSON::Any.new(query)})
    chat.add_message(role: :assistant, content: nil, tool_calls: {id => call})
    chat.add_message(role: :tool, content: search(chat, query).to_json, tool_call_id: id)
  end

  def self.search_tools : Hash(String, CrystalLLM::Tool)
    [Found.new("newsletter_send", "Sends a mailing"), Found.new("news_search", "Finds articles"),
     Found.new("clip_save", "Saves a clip from the news"), Found.new("stock_price", "Looks up a ticker")]
      .to_h { |found| {found.name, found.as(CrystalLLM::Tool)} }
  end

  def self.loaded(result) : Array(String)
    result.as(JSON::Any)["loaded"].as_a.map(&.as_s)
  end
end

describe CrystalLLM::Chat do
  describe "on a fallback without tool search, for a model that has it" do
    it "loads the tools the fallback searched for" do
      answers = [ChatClientToolSearchSpec.mistral_call("tool_search", {query: "select:weather_lookup"}),
                 ChatClientToolSearchSpec.mistral_call("weather_lookup", {city: "Berlin"}),
                 ChatClientToolSearchSpec.mistral_answer(content: "Sunny")]
      handler = ->(context : HTTP::Server::Context, _count : Int32) do
        context.response.content_type = "application/json"
        if context.request.path.ends_with?("/messages")
          context.response.status_code = 529
          context.response.print(%({"error": {"message": "overloaded"}}))
        else
          context.response.print(answers.shift)
        end
      end
      TransportSpec.with_server(handler) do |base, requests|
        config = CrystalLLM.config
        CrystalLLM::Provider.register(:anthropic, CrystalLLM::Providers::Anthropic)
        CrystalLLM::Provider.register(:mistral, CrystalLLM::Providers::Mistral)
        config.anthropic_api_key = "test-key"
        config.anthropic_api_base = base
        config.mistral_api_key = "test-key"
        config.mistral_api_base = "#{base}/v1"
        config.max_retries = 0
        chat = CrystalLLM.chat(model: "claude-sonnet-4-6", provider: :anthropic)
          .with_tools(ChatClientToolSearchSpec::WeatherLookup, defer: true).with_fallbacks("mistral-small-latest")

        chat.ask("Weather in Berlin?").content.should eq("Sunny")
        offered = requests.reject(&.resource.ends_with?("/messages")).map do |request|
          JSON.parse(request.body)["tools"].as_a.map(&.["function"]["name"].as_s)
        end
        offered.should eq([%w[tool_search], %w[tool_search weather_lookup], %w[tool_search weather_lookup]])
        chat.messages.reverse.find!(&.tool_result?).content.should eq("Sunny in Berlin")
      end
    end
  end

  describe "on a provider without tool search" do
    it "offers the tools that are not deferred and a tool_search tool" do
      chat = ChatClientToolSearchSpec.chat
      chat.add_message(role: :user, content: "Hi")

      ChatClientToolSearchSpec.declared(chat).should eq(%w[current_time tool_search])
    end

    it "lists the deferred tools in the search tool" do
      ChatClientToolSearchSpec.chat.tools["tool_search"].description.not_nil!
        .should contain("weather_lookup, stock_price, news_search")
    end

    it "loads the tools a search found for the next requests, after the others" do
      chat = ChatClientToolSearchSpec.chat
      chat.add_message(role: :user, content: "What is the weather in Berlin?")
      ChatClientToolSearchSpec.searched(chat, "weather city")

      ChatClientToolSearchSpec.declared(chat).should eq(%w[current_time tool_search weather_lookup])
    end

    it "appends tools loaded later in the order they were loaded" do
      chat = ChatClientToolSearchSpec.chat
      chat.add_message(role: :user, content: "Stocks, then weather")
      ChatClientToolSearchSpec.searched(chat, "stock price")
      ChatClientToolSearchSpec.searched(chat, "weather", id: "search_2")

      ChatClientToolSearchSpec.declared(chat).should eq(%w[current_time tool_search stock_price weather_lookup])
    end

    it "keeps offering a deferred tool the conversation called" do
      chat = ChatClientToolSearchSpec.chat
      call = CrystalLLM::ToolCall.new(id: "call_1", name: "news_search", arguments: {"topic" => JSON::Any.new("Ruby")})
      chat.add_message(role: :user, content: "News?")
      chat.add_message(role: :assistant, content: nil, tool_calls: {"call_1" => call})
      chat.add_message(role: :tool, content: "No news", tool_call_id: "call_1")

      ChatClientToolSearchSpec.declared(chat).should eq(%w[current_time tool_search news_search])
    end

    it "loads tools by name with select:, in the order named" do
      result = ChatClientToolSearchSpec.search(ChatClientToolSearchSpec.chat, "select:news_search, stock_price, missing")

      result["loaded"].should eq(%w[news_search stock_price])
      result["not_loaded"].should eq(%w[missing])
    end

    it "reports the names it could not load when select: matches nothing" do
      result = ChatClientToolSearchSpec.search(ChatClientToolSearchSpec.chat, "select:missing")

      result["loaded"].as_a.should be_empty
      result["not_loaded"].should eq(%w[missing])
      result["error"].as_s.should contain("weather_lookup")
    end

    it "says which tools there are when nothing matches" do
      result = ChatClientToolSearchSpec.search(ChatClientToolSearchSpec.chat, "calendar")

      result["loaded"].as_a.should be_empty
      result["error"].as_s.should contain("weather_lookup, stock_price, news_search")
    end

    it "loads nothing for a search result it cannot read" do
      chat = ChatClientToolSearchSpec.chat
      call = CrystalLLM::ToolCall.new(id: "search_1", name: "tool_search", arguments: {"query" => JSON::Any.new("x")})
      chat.add_message(role: :user, content: "Hi")
      chat.add_message(role: :assistant, content: nil, tool_calls: {"search_1" => call})
      chat.add_message(role: :tool, content: "not json", tool_call_id: "search_1")

      ChatClientToolSearchSpec.declared(chat).should eq(%w[current_time tool_search])
    end

    it "searches a copy's own deferred tools" do
      chat = ChatClientToolSearchSpec.chat
      chat.tools
      copy = chat.dup.with_tools(ChatClientToolSearchSpec::BondPrice.new.defer)

      copy.tools["tool_search"].description.not_nil!.should contain("bond_price")
      chat.tools["tool_search"].description.not_nil!.should_not contain("bond_price")
    end

    it "loads a deferred namespaced tool by its joined name" do
      chat = ChatClientToolSearchSpec.chat
      chat.with_tools(ChatClientToolSearchSpec::CustomerLookup, defer: true)
      chat.add_message(role: :user, content: "Find Ada")
      ChatClientToolSearchSpec.searched(chat, "customer")

      ChatClientToolSearchSpec.declared(chat).should eq(%w[current_time tool_search crm_customer_lookup])
    end

    it "offers no search tool when nothing is deferred" do
      plain = ChatClientToolSearchSpec.plain_chat.with_tools(ChatClientToolSearchSpec::CurrentTime)

      plain.tools.keys.should eq(%w[current_time])
    end
  end

  describe "on xAI, whose tool search is limited to alpha accounts" do
    it "sends a tool_search function and no deferred tools, so any key can use them" do
      grok = ChatClientToolSearchSpec.grok
      grok.with_tools(ChatClientToolSearchSpec::WeatherLookup, defer: true).add_message(role: :user, content: "Hi")

      tools = grok.render["tools"].as_a

      tools.map(&.["name"]?).should eq(%w[tool_search])
      tools.to_json.should_not contain("defer_loading")
    end

    it "loads a deferred tool through its own search and calls it" do
      cassette = "chat_on_xai_whose_tool_search_is_limited_to_alpha_accounts_" \
                 "loads_a_deferred_tool_through_its_own_search_and_calls_it"
      RecordedChat.with_server(cassette) do |base, requests|
        chat = ChatClientToolSearchSpec.grok(base).with_tools(ChatClientToolSearchSpec::WeatherLookup,
          ChatClientToolSearchSpec::StockPrice, defer: true)

        response = chat.ask("What is the weather in Berlin right now? Use your tools.")

        calls = chat.messages.select(&.tool_call?).flat_map { |message| message.tool_calls.values.map(&.name) }
        calls.should contain("tool_search")
        calls.should contain("weather_lookup")
        response.content.to_s.should match(/sunny/i)
        requests.size.should eq(RecordedChat.interactions(cassette).size)
      end
    end
  end

  describe "on a provider with tool search" do
    it "leaves the search to the provider" do
      CrystalLLM::Provider.register(:anthropic, CrystalLLM::Providers::Anthropic)
      CrystalLLM.config.anthropic_api_key = "test"
      native = CrystalLLM.chat(model: "claude-haiku-4-5", provider: :anthropic)
        .with_tools(ChatClientToolSearchSpec::WeatherLookup, defer: true)

      native.tools.keys.should eq(%w[weather_lookup])
      names = native.render["tools"].as_a.compact_map(&.["name"]?.try(&.as_s))
      names.should contain("weather_lookup")
      names.should contain("tool_search_tool_bm25")
    end
  end

  it "defers one instance of a tool class" do
    chat = ChatClientToolSearchSpec.plain_chat

    chat.with_tools(ChatClientToolSearchSpec::WeatherLookup.new.defer, ChatClientToolSearchSpec::StockPrice.new)

    chat.deferred_tools.keys.should eq(%w[weather_lookup])
    ChatClientToolSearchSpec::WeatherLookup.new.deferred?.should be_false
  end

  describe CrystalLLM::Tools::Search do
    it "loads every tool named with select:, whatever the limit" do
      search = CrystalLLM::Tools::Search.new(-> { ChatClientToolSearchSpec.search_tools })
      result = search.call(query: "select:news_search,clip_save,stock_price", limit: 2)

      ChatClientToolSearchSpec.loaded(result).should eq(%w[news_search clip_save stock_price])
      result.as(JSON::Any).as_h.has_key?("not_loaded").should be_false
    end

    it "ranks a word of the name over part of it, and that over the description" do
      search = CrystalLLM::Tools::Search.new(-> { ChatClientToolSearchSpec.search_tools })

      ChatClientToolSearchSpec.loaded(search.call(query: "news")).should eq(%w[news_search newsletter_send clip_save])
    end

    it "matches parameter names" do
      search = CrystalLLM::Tools::Search.new(-> { ChatClientToolSearchSpec.search_tools })

      ChatClientToolSearchSpec.loaded(search.call(query: "query", limit: 1)).should eq(%w[newsletter_send])
    end

    it "loads at most the limit, between 1 and 20" do
      search = CrystalLLM::Tools::Search.new(-> { ChatClientToolSearchSpec.search_tools })

      ChatClientToolSearchSpec.loaded(search.call(query: "news", limit: 0)).size.should eq(1)
      ChatClientToolSearchSpec.loaded(search.call(query: "query", limit: 50)).size.should eq(4)
    end

    it "finds and loads namespaced tools by their qualified names" do
      tools = ChatClientToolSearchSpec.search_tools
      search = CrystalLLM::Tools::Search.new(-> { tools })
      tools["crm_news_search"] = ChatClientToolSearchSpec::Found.new("news_search", "Finds customer notes")

      ChatClientToolSearchSpec.loaded(search.call(query: "crm")).should eq(%w[crm_news_search])
      search.call(query: "select:crm_news_search").as(JSON::Any)["tools"].should eq(
        JSON.parse(%([{"name": "crm_news_search", "description": "Finds customer notes"}])))
    end

    it "takes only a query and a limit" do
      schema = CrystalLLM::Tools::Search.new(-> { ChatClientToolSearchSpec.search_tools }).parameters_schema.not_nil!

      schema["required"].should eq(%w[query])
      schema["additionalProperties"].should eq(false)
    end

    it "shortens long descriptions in its result" do
      tools = ChatClientToolSearchSpec.search_tools
      search = CrystalLLM::Tools::Search.new(-> { tools })
      tools["news_search"] = ChatClientToolSearchSpec::Found.new("news_search", "#{"a" * 199}b")
      tools["clip_save"] = ChatClientToolSearchSpec::Found.new("clip_save", "c" * 201)

      found = search.call(query: "select:news_search,clip_save").as(JSON::Any)["tools"].as_a
      described = found.to_h { |tool| {tool["name"].as_s, tool["description"].as_s} }

      described["news_search"].should eq("#{"a" * 199}b")
      described["clip_save"].should eq("#{"c" * 197}...")
    end
  end
end
