# ported from spec/ruby_llm/protocols/anthropic/tools_spec.rb and
# tools_tool_search_spec.rb @ ruby_llm 2.3.0
require "../anthropic_helper"

private alias Tools = CrystalLLM::Protocols::Anthropic::Tools

private class WeatherLookupTool < CrystalLLM::Tool
  description "Looks up the current weather for a city."
  defer
  parameter :city, description: "City name"

  def execute(city : String)
    "weather in #{city}"
  end
end

private class BareParameterTool < CrystalLLM::Tool
  description "Weather"
  parameter :city

  def execute(city : String)
    city
  end
end

private class CurrentTimeTool < CrystalLLM::Tool
  description "Returns the current time."

  def execute
    "now"
  end
end

private def anthropic_chat : CrystalLLM::Chat
  CrystalLLM::Provider.register(:anthropic, CrystalLLM::Providers::Anthropic)
  CrystalLLM.config.anthropic_api_key = "test"
  CrystalLLM::Chat.new(model: "claude-haiku-4-5", provider: :anthropic)
end

private def j(text : String) : JSON::Any
  AnthropicSpec.j(text)
end

private def protocol
  AnthropicSpec.protocol
end

private def tool_call_message(content : String?, **options) : CrystalLLM::Message
  AnthropicSpec.assistant(content, **options,
    tool_calls: [AnthropicSpec.tool_call("tool_123", "test_tool", %({"arg1": "value1"}))])
end

private TOOL_USE = %({"type": "tool_use", "id": "tool_123", "name": "test_tool", "input": {"arg1": "value1"}})

private SEARCH_USE = %({"type": "server_tool_use", "id": "srv_1", "name": "tool_search_tool_bm25",
  "input": {"query": "weather"}})
private SEARCH_RESULT = %({"type": "tool_search_tool_result", "tool_use_id": "srv_1",
  "content": {"type": "tool_search_tool_search_result",
              "tool_references": [{"type": "tool_reference", "tool_name": "weather_lookup"}]}})

private def searched_message : CrystalLLM::Message
  AnthropicSpec.assistant("searching",
    raw_content: j(%([{"type": "text", "text": "searching"}, #{SEARCH_USE}, #{SEARCH_RESULT},
      {"type": "server_tool_use", "id": "srv_2", "name": "web_search", "input": {}},
      {"type": "tool_use", "id": "t1", "name": "weather_lookup", "input": {"city": "B"}}])),
    tool_calls: {"t1" => AnthropicSpec.tool_call("t1", "weather_lookup", %({"city": "B"}))})
end

private def types(message : JSON::Any | Hash(String, JSON::Any)) : Array(String)
  message["content"].as_a.map(&.["type"].as_s)
end

private def replayed(message : CrystalLLM::Message, tools : String) : JSON::Any
  payload = protocol.json(tools: j(tools), messages: [protocol.render_message(message)])
  Tools.apply_tool_search(payload)["messages"].as_a.first
end

private def payload_tools(*tools : CrystalLLM::Tool) : Array(JSON::Any)
  payload = protocol.json(tools: tools.map { |tool| Tools.function_for(tool) }.to_a, messages: [] of JSON::Any)
  Tools.apply_tool_search(payload)["tools"].as_a
end

describe CrystalLLM::Protocols::Anthropic::Tools do
  describe ".programmatic_tool_use?" do
    code_caller = %({"type": "code_execution_20260120", "tool_id": "srvtoolu_abc123"})

    it "is true for a tool call that code made" do
      Tools.programmatic_tool_use?(j(%({"type": "tool_use", "caller": #{code_caller}}))).should be_true
    end

    it "is false for a tool call the model made" do
      Tools.programmatic_tool_use?(j(%({"type": "tool_use", "caller": {"type": "direct"}}))).should be_false
      Tools.programmatic_tool_use?(j(%({"type": "tool_use"}))).should be_false
    end

    it "is false for a block that is no tool call" do
      Tools.programmatic_tool_use?(j(%({"type": "text", "caller": #{code_caller}}))).should be_false
    end
  end

  describe "#render_tool_call_with_thinking" do
    it "formats a message with content and tool call" do
      JSON::Any.new(protocol.render_tool_call_with_thinking(tool_call_message("Some content"))).should eq(
        j(%({"role": "assistant", "content": [{"type": "text", "text": "Some content"}, #{TOOL_USE}]})))
    end

    it "formats a message with only a tool call when it has no content or empty content" do
      [nil, ""].each do |content|
        JSON::Any.new(protocol.render_tool_call_with_thinking(tool_call_message(content))).should eq(
          j(%({"role": "assistant", "content": [#{TOOL_USE}]})))
      end
    end

    it "formats attachments before tool calls" do
      message = tool_call_message("Read this before calling the tool",
        attachments: [AnthropicSpec.fixture("ruby.txt")])

      content = protocol.render_tool_call_with_thinking(message)["content"].as_a

      content[0].should eq(j(%({"type": "text", "text": "Read this before calling the tool"})))
      content[1]["type"].should eq("text")
      content[1]["text"].as_s.should contain("<file name='ruby.txt' mime_type='text/plain'>")
      content[2]["id"].should eq("tool_123")
    end

    it "formats messages with multiple tool calls correctly" do
      tool_calls = %w[tool_1 tool_2 tool_3].to_h { |id| {id, AnthropicSpec.tool_call(id, "dice_roll")} }
      message = AnthropicSpec.assistant("Rolling dice 3 times", tool_calls: tool_calls)

      formatted = protocol.render_tool_call_with_thinking(message)

      formatted["role"].should eq("assistant")
      content = formatted["content"].as_a
      content.size.should eq(4)
      content[0].should eq(j(%({"type": "text", "text": "Rolling dice 3 times"})))
      content[1..].map(&.["type"].as_s).uniq!.should eq(%w[tool_use])
      content[1..].map(&.["id"].as_s).should eq(%w[tool_1 tool_2 tool_3])
      content[1..].map(&.["name"].as_s).uniq!.should eq(%w[dice_roll])
    end

    it "does not include empty text content with tool calls" do
      message = AnthropicSpec.assistant("", tool_calls: {"tool_1" => AnthropicSpec.tool_call("tool_1", "dice_roll")})

      types(protocol.render_tool_call_with_thinking(message)).should eq(%w[tool_use])
    end

    it "names the toolset of a namespaced call" do
      call = AnthropicSpec.tool_call("tool_1", "click", namespace: "browser")
      message = AnthropicSpec.assistant("", tool_calls: {"tool_1" => call})

      protocol.render_tool_call_with_thinking(message)["content"].as_a.first.should eq(
        j(%({"type": "tool_use", "id": "tool_1", "name": "click", "input": {}, "toolset_name": "browser"})))
    end
  end

  describe ".render_tool_result" do
    it "formats a tool result message" do
      result = Tools.render_tool_result(AnthropicSpec.tool_result("Tool result", "tool_123"))

      JSON::Any.new(result).should eq(j(%({"role": "user", "content": [{"type": "tool_result",
        "tool_use_id": "tool_123", "content": [{"type": "text", "text": "Tool result"}]}]})))
    end

    it "uses a placeholder when the tool returns no content or only whitespace" do
      ["", " \n"].each do |content|
        result = Tools.render_tool_result(AnthropicSpec.tool_result(content, "tool_123"))

        result["content"].as_a.first["content"].should eq(j(%([{"type": "text", "text": "(no output)"}])))
      end
    end

    it "sends the attachments of a result without a placeholder" do
      message = AnthropicSpec.tool_result("", "tool_123", attachments: [AnthropicSpec.fixture("ruby.png")])

      Tools.render_tool_result_content(message).map(&.["type"].as_s).should eq(%w[image])
    end

    it "leaves the result of a namespaced call that did not fail as it is" do
      call = AnthropicSpec.tool_call("tool_1", "click", namespace: "browser")
      block = Tools.render_tool_result_block(AnthropicSpec.tool_result("Clicked", "tool_1"), tool_call: call)

      JSON::Any.new(block).should eq(j(%({"type": "tool_result", "tool_use_id": "tool_1",
        "content": [{"type": "text", "text": "Clicked"}], "toolset_name": "browser"})))
    end
  end

  describe "#extract_tool_calls" do
    it "keys streaming tool call starts by content block index" do
      tool_calls = protocol.extract_tool_calls(j(%({"type": "content_block_start", "index": 2,
        "content_block": {"type": "tool_use", "id": "tool_2", "name": "search", "input": {}}})).as_h).not_nil!

      tool_calls.keys.should eq([2])
      call = tool_calls[2_i64]
      {call.id, call.provider_call_id, call.name}.should eq({nil, "tool_2", "search"})
    end

    it "keys streaming tool call argument deltas by content block index" do
      tool_calls = protocol.extract_tool_calls(j(%({"type": "content_block_delta", "index": 2,
        "delta": {"type": "input_json_delta", "partial_json": "{\\"query\\":\\"market news\\"}"}})).as_h).not_nil!

      tool_calls.keys.should eq([2])
      call = tool_calls[2_i64]
      {call.id, call.name}.should eq({nil, ""})
      call.arguments_fragment.should eq(%({"query":"market news"}))
    end

    it "reads no tool call from a text block" do
      protocol.extract_tool_calls(j(%({"type": "content_block_start", "index": 0,
        "content_block": {"type": "text", "text": ""}})).as_h).should be_nil
      protocol.extract_tool_calls(j(%({"type": "ping"})).as_h).should be_nil
    end
  end

  describe ".parse_tool_calls" do
    it "parses multiple tool calls from content blocks" do
      tool_calls = Tools.parse_tool_calls(j(%([
        {"type": "text", "text": "Rolling dice"},
        {"type": "tool_use", "id": "tool_1", "name": "dice_roll", "input": {}},
        {"type": "tool_use", "id": "tool_2", "name": "dice_roll", "input": {}},
        {"type": "tool_use", "id": "tool_3", "name": "dice_roll", "input": {}}
      ]))).not_nil!

      tool_calls.keys.should eq(%w[tool_1 tool_2 tool_3])
      tool_calls.values.map(&.name).uniq!.should eq(%w[dice_roll])
    end

    it "handles a single tool call" do
      tool_calls = Tools.parse_tool_calls(
        j(%({"type": "tool_use", "id": "tool_1", "name": "dice_roll", "input": {}}))).not_nil!

      tool_calls.size.should eq(1)
      tool_calls["tool_1"].name.should eq("dice_roll")
    end

    it "returns nil for empty or nil input" do
      Tools.parse_tool_calls(nil).should be_nil
      Tools.parse_tool_calls([] of JSON::Any).should be_nil
    end

    it "refuses two calls that share an id" do
      expect_raises(CrystalLLM::Error, /Duplicate tool call ID/) do
        Tools.parse_tool_calls(j(%([{"type": "tool_use", "id": "tool_1", "name": "a", "input": {}},
                                    {"type": "tool_use", "id": "tool_1", "name": "b", "input": {}}])))
      end
    end
  end

  describe ".build_tool_choice" do
    it "passes auto and none through" do
      Tools.build_tool_choice(j(%({"choice": "auto"})).as_h).should eq(j(%({"type": "auto"})))
      Tools.build_tool_choice(j(%({"choice": "none", "calls": "one"})).as_h).should eq(j(%({"type": "none"})))
    end

    it "asks for any tool when one is required" do
      Tools.build_tool_choice(j(%({"choice": "required", "calls": "many"})).as_h).should eq(
        j(%({"type": "any", "disable_parallel_tool_use": false})))
    end

    it "names a specific tool" do
      Tools.build_tool_choice(j(%({"choice": "weather", "calls": "one"})).as_h).should eq(
        j(%({"type": "tool", "name": "weather", "disable_parallel_tool_use": true})))
    end

    it "defaults to auto when only the number of calls is set" do
      Tools.build_tool_choice(j(%({"choice": null, "calls": "one"})).as_h).should eq(
        j(%({"type": "auto", "disable_parallel_tool_use": true})))
    end
  end

  describe ".render_tool_result_content" do
    it "renders search results as citable search_result blocks" do
      results = CrystalLLM::SearchResults.new(
        {title: "Guide", url: "https://example.com/guide", text: "Ruby is fun."},
        {title: "Notes", text: "Matz, 1993."})
      message = AnthropicSpec.tool_result(results.to_json, "tool_1")

      Tools.render_tool_result_content(message).should eq(j(%([
        {"type": "search_result", "source": "https://example.com/guide", "title": "Guide",
         "content": [{"type": "text", "text": "Ruby is fun."}], "citations": {"enabled": true}},
        {"type": "search_result", "source": "Notes", "title": "Notes",
         "content": [{"type": "text", "text": "Matz, 1993."}], "citations": {"enabled": true}}
      ])).as_a)
    end

    it "labels a search result with its source_id in place of its url" do
      results = CrystalLLM::SearchResults.new(title: "Guide", url: "https://example.com/guide",
        source_id: "gid://app/Document/42", text: "Ruby is fun.")
      message = AnthropicSpec.tool_result(results.to_json, "tool_1")

      Tools.render_tool_result_content(message).first["source"].should eq("gid://app/Document/42")
    end
  end

  describe ".function_for" do
    it "declares the schema a tool provides" do
      schema = j(%({"type": "object", "properties": {"city": {"type": "string"}}})).as_h
      tool = AnthropicSpec.tool("weather", "Weather", parameters_schema: schema)

      JSON::Any.new(Tools.function_for(tool)).should eq(
        j(%({"name": "weather", "description": "Weather", "input_schema": #{schema.to_json}})))
    end

    it "does not put strict inside the schema for declared parameters" do
      definition = Tools.function_for(WeatherLookupTool.new)

      definition["input_schema"].as_h.has_key?("strict").should be_false
      definition.has_key?("strict").should be_false
    end

    it "builds a schema from declared parameters when the tool supplies no schema" do
      Tools.function_for(BareParameterTool.new)["input_schema"].should eq(j(%({"type": "object",
        "properties": {"city": {"type": "string"}}, "required": ["city"], "additionalProperties": false})))
    end

    it "preserves a strict parameter and an explicit top-level strict option" do
      schema = j(%({"type": "object", "properties": {"strict": {"type": "boolean"}}, "additionalProperties": false,
        "required": ["strict"], "strict": true})).as_h
      tool = AnthropicSpec.tool("check", "Check", parameters_schema: schema,
        provider_options: j(%({"strict": true})).as_h)

      definition = Tools.function_for(tool)

      definition["strict"].should eq(true)
      definition["input_schema"].should eq(JSON::Any.new(schema.reject("strict")))
      schema.has_key?("strict").should be_true
    end

    it "declares an empty object schema for a tool without parameters" do
      Tools.function_for(AnthropicSpec.tool("ping", "Ping"))["input_schema"].should eq(j(%({"type": "object",
        "properties": {}, "required": [], "additionalProperties": false})))
    end

    it "omits defer_loading for a bare tool" do
      Tools.function_for(AnthropicSpec.tool("a")).has_key?("defer_loading").should be_false
    end

    it "emits defer_loading: true for a deferred tool" do
      Tools.function_for(AnthropicSpec.tool("a", deferred: true))["defer_loading"].should eq(true)
    end

    it "renders cache_control alongside defer_loading and leaves the combination to Anthropic" do
      deferred = AnthropicSpec.tool("a", deferred: true,
        provider_options: j(%({"cache_control": {"type": "ephemeral"}})).as_h)

      function = Tools.function_for(deferred)

      function["defer_loading"].should eq(true)
      function["cache_control"].should eq(j(%({"type": "ephemeral"})))
    end

    it "leaves namespaced tools to their toolset" do
      tools = AnthropicSpec.tools(AnthropicSpec.tool("weather"), AnthropicSpec.tool("click", namespace: "browser"))

      Tools.render_tools(tools).map(&.["name"].as_s).should eq(%w[weather])
    end
  end

  describe ".apply_tool_search" do
    it "keeps messages with plain text content when it strips tool search blocks" do
      payload = j(%({"messages": [{"role": "user", "content": "Hello"}]})).as_h

      Tools.apply_tool_search(payload)["messages"].should eq(j(%([{"role": "user", "content": "Hello"}])))
    end

    it "does not add the search tool when nothing is deferred" do
      payload_tools(AnthropicSpec.tool("a")).map(&.["name"].as_s).should eq(%w[a])
    end

    it "adds the BM25 search tool once when any tool is deferred" do
      tools = payload_tools(AnthropicSpec.tool("a"), AnthropicSpec.tool("b", deferred: true))

      tools.last.should eq(JSON::Any.new(Tools::NATIVE_TOOL_SEARCH))
      tools.count { |tool| tool["type"]? == "tool_search_tool_bm25_20251119" }.should eq(1)
    end
  end

  describe ".tool_search_block?" do
    it "matches the BM25 server_tool_use and its result, but not other server tools" do
      Tools.tool_search_block?(j(SEARCH_USE)).should be_true
      Tools.tool_search_block?(j(SEARCH_RESULT)).should be_true
      Tools.tool_search_block?(j(%({"type": "server_tool_use", "name": "tool_search_tool_regex"}))).should be_true
      Tools.tool_search_block?(j(%({"type": "server_tool_use", "name": "web_search"}))).should be_false
      Tools.tool_search_block?(j(%({"type": "text", "text": "hi"}))).should be_false
    end
  end

  describe "parse_completion_body with tool search" do
    parse = ->(content : String) do
      AnthropicSpec.parse(AnthropicSpec.body(content, usage: %({"input_tokens": 1, "output_tokens": 1}),
        stop_reason: "tool_use"))
    end

    it "keeps the raw blocks for replay" do
      content = %([{"type": "text", "text": "searching"}, #{SEARCH_USE}, #{SEARCH_RESULT}])

      parse.call(content).raw_content.should eq(j(content))
    end

    it "keeps no raw content for an ordinary answer" do
      parse.call(%([{"type": "text", "text": "hi"}])).raw_content.should be_nil
    end
  end

  describe "history replay of tool-search blocks through raw_content" do
    it "replays the search pair verbatim while the request still declares deferred tools" do
      types(protocol.render_message(searched_message)).should eq(
        %w[text server_tool_use tool_search_tool_result server_tool_use tool_use])
    end

    it "drops only the search pair when the request declares no search tool" do
      message = searched_message
      formatted = replayed(message, %([{"name": "a"}]))

      types(formatted).should eq(%w[text server_tool_use tool_use])
      formatted["content"][1]["name"].should eq("web_search")
      message.raw_content.not_nil!.as_a.size.should eq(5)
    end

    it "drops a turn that held nothing but the search pair" do
      message = AnthropicSpec.assistant("", raw_content: j("[#{SEARCH_USE}, #{SEARCH_RESULT}]"))
      payload = protocol.json(messages: [protocol.render_message(AnthropicSpec.user("hi")),
                                         protocol.render_message(message)])

      Tools.apply_tool_search(payload)["messages"].as_a.map(&.["role"].as_s).should eq(%w[user])
    end

    it "keeps the pair while a deferred tool or a configured search tool is declared" do
      regex = %([{"type": "tool_search_tool_regex_20251119", "name": "tool_search_tool_regex"}])

      types(replayed(searched_message, %([{"name": "a", "defer_loading": true}]))).should contain(
        "tool_search_tool_result")
      types(replayed(searched_message, regex)).should contain("tool_search_tool_result")
    end
  end

  describe "end-to-end request payload via Chat#render" do
    it "sends defer_loading: true on deferred tools and appends the BM25 primitive" do
      chat = anthropic_chat
      chat.with_tools(WeatherLookupTool)
      chat.with_tools(CurrentTimeTool)
      chat.ask_later("hi")

      tools = chat.render["tools"].as_a
      weather = tools.find! { |tool| tool["name"]? == "weather_lookup" }
      current = tools.find! { |tool| tool["name"]? == "current_time" }

      weather["defer_loading"].should eq(true)
      current.as_h.has_key?("defer_loading").should be_false
      tools.count { |tool| tool["type"]? == "tool_search_tool_bm25_20251119" }.should eq(1)
    end

    it "uses a configured search tool instead of adding the BM25 primitive" do
      chat = anthropic_chat
      chat.with_tools(WeatherLookupTool, CurrentTimeTool)
      chat.with_provider_tools(j(%({"type": "tool_search_tool_regex_20251119", "name": "tool_search_tool_regex"})).as_h)
      chat.ask_later("hi")

      types = chat.render["tools"].as_a.compact_map(&.["type"]?.try(&.as_s))
      types.should eq(%w[tool_search_tool_regex_20251119])
    end
  end

  describe "client toolsets" do
    it "answers for the calls a failed action of the same toolset skipped" do
      protocol.skipped_tool_call_error(AnthropicSpec.tool_call("t1", "click", namespace: "browser")).should eq(
        "Not executed: an earlier action in this turn failed.")
      protocol.skipped_tool_call_error(AnthropicSpec.tool_call("t1", "key", namespace: "computer")).should eq(
        "Not executed: an earlier computer action in this turn failed.")
      protocol.skipped_tool_call_error(AnthropicSpec.tool_call("t1", "lookup", namespace: "crm")).should be_nil
      protocol.skipped_tool_call_error(AnthropicSpec.tool_call("t1", "lookup")).should be_nil
    end

    it "keeps its own toolsets native and flattens every other namespace" do
      protocol.native_tool_namespace?("browser").should be_true
      protocol.native_tool_namespace?("crm").should be_false
      protocol.tool_search?.should be_true

      tools = AnthropicSpec.tools(AnthropicSpec.tool("lookup", namespace: "crm"))
      payload = protocol.render([AnthropicSpec.user("hi")], tools: tools, temperature: nil)

      payload["tools"].as_a.map(&.["name"].as_s).should eq(%w[crm_lookup])
    end
  end
end
