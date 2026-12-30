# ported from spec/ruby_llm/protocols/responses/tools_tool_search_spec.rb and the tool
# examples of spec/ruby_llm/protocols/responses/chat_spec.rb @ ruby_llm 2.3.0
#
# The examples ruby_llm runs through `Chat#render` and `Chat#count_tokens`
# go through `Protocol#render` and `Protocol#count_tokens` here.
require "../responses_helper"

private def j(text : String) : JSON::Any
  ResponsesSpec.json(text)
end

private def user(content : String) : CrystalLLM::Message
  ResponsesSpec.user(content)
end

private def tool(name : String, description : String? = "#{name} desc", **options) : CrystalLLM::Tool
  ResponsesSpec.tool(name, description, **options)
end

private def render_payload(messages, **options) : JSON::Any
  ResponsesSpec.render_payload(messages, **options)
end

private def render(tools : Hash(String, CrystalLLM::Tool), messages = [user("hi")], **options) : JSON::Any
  JSON::Any.new(ResponsesSpec.protocol.render(messages, **options, tools: tools, temperature: nil))
end

private def provider_tools(*names, **with_options) : Array(CrystalLLM::Tools::ProviderTools::Entry)
  CrystalLLM::Tools::ProviderTools.normalize(names.to_a, with_options)
end

private SEARCH_ITEMS = %([
  {"type": "tool_search_call", "id": "ts_1"},
  {"type": "tool_search_output", "tools": [{"name": "weather_lookup"}]},
  {"type": "function_call", "call_id": "c1", "name": "weather_lookup", "arguments": "{}",
   "namespace": "weather_lookup"}
])

private def search_message : CrystalLLM::Message
  CrystalLLM::Message.new(role: "assistant", content: nil, raw_content: j(SEARCH_ITEMS),
    tool_calls: {"c1" => CrystalLLM::ToolCall.new(id: "c1", name: "weather_lookup",
      arguments: {} of String => JSON::Any)})
end

private def replayed(tools : String) : Array(JSON::Any)
  protocol = ResponsesSpec.protocol
  payload = {"tools" => j(tools), "input" => JSON::Any.new(protocol.render_assistant_items(search_message))}
  protocol.tool_search(payload)["input"].as_a
end

describe CrystalLLM::Protocols::Responses::Tools do
  describe "#tool_for" do
    it "uses flat non-strict function definitions" do
      weather = tool("weather", "Looks up weather")

      payload = render_payload([user("hi")], tools: ResponsesSpec.tools(weather))

      payload["tools"].should eq(j(%([{"type": "function", "name": "weather", "description": "Looks up weather",
                                       "parameters": {"type": "object"}, "strict": false}])))
    end

    it "lets tools opt into strict mode via provider_options" do
      weather = tool("weather", "Looks up weather", provider_options: j(%({"strict": true})).as_h)

      payload = render_payload([user("hi")], tools: ResponsesSpec.tools(weather))

      payload["tools"][0]["strict"].should eq(true)
    end

    it "omits defer_loading for a bare tool" do
      ResponsesSpec.protocol.tool_for(tool("a")).has_key?("defer_loading").should be_false
    end

    it "emits defer_loading: true for a deferred tool" do
      ResponsesSpec.protocol.tool_for(tool("a", deferred: true))["defer_loading"].should eq(true)
    end
  end

  describe "#render_tools" do
    it "groups the tools of a namespace under it, after the ordinary ones" do
      tools = ResponsesSpec.tools(
        tool("lookup", "Finds a customer", namespace: "crm"),
        tool("weather", "Looks up weather"),
        tool("update", "Updates a customer", namespace: "crm", namespace_description: "Customer records"),
        tool("pay", "Pays an invoice", namespace: "billing"))

      rendered = render_payload([user("hi")], tools: tools)["tools"]

      rendered.as_a.map(&.["name"]).should eq(%w[weather crm billing])
      rendered[1]["type"].should eq("namespace")
      rendered[1]["description"].should eq("Customer records")
      rendered[1]["tools"].as_a.map(&.["name"]).should eq(%w[lookup update])
      rendered[1]["tools"][0]["type"].should eq("function")
      rendered[2].as_h.has_key?("description").should be_false
    end

    it "raises for a namespace named browser, which the API reserves and drops" do
      screenshot = tool("screenshot", "Takes a screenshot", namespace: "browser")

      expect_raises(CrystalLLM::Error, /namespace "browser" is reserved/) do
        render_payload([user("hi")], tools: ResponsesSpec.tools(screenshot))
      end
    end

    it "leaves computer members to the native computer tool instead of declaring functions" do
      screenshot = tool("screenshot", "Takes a screenshot", namespace: "computer")

      render_payload([user("hi")], tools: ResponsesSpec.tools(screenshot))["tools"].should eq(j("[]"))
    end
  end

  describe "tool choice" do
    it "sends the choice and whether calls may run in parallel" do
      tools = ResponsesSpec.tools(tool("weather"))
      render = ->(prefs : String) do
        JSON::Any.new(ResponsesSpec.protocol.render_payload([user("hi")], tools: tools, temperature: nil,
          model: ResponsesSpec.model, tool_prefs: j(prefs).as_h))
      end

      required = render.call(%({"choice": "required", "calls": "one"}))
      named = render.call(%({"choice": "weather", "calls": "many"}))
      none = render.call(%({"choice": null, "calls": null}))

      required["tool_choice"].should eq("required")
      required["parallel_tool_calls"].should eq(false)
      named["tool_choice"].should eq(j(%({"type": "function", "name": "weather"})))
      named["parallel_tool_calls"].should eq(true)
      none.as_h.has_key?("tool_choice").should be_false
      none.as_h.has_key?("parallel_tool_calls").should be_false
    end

    it "builds each kind of choice" do
      protocol = ResponsesSpec.protocol

      %w[auto none required].each { |choice| protocol.build_tool_choice(choice).should eq(choice) }
      protocol.build_tool_choice(:auto).should eq("auto")
      protocol.build_tool_choice(JSON::Any.new("lookup")).should eq(j(%({"type": "function", "name": "lookup"})))
    end

    it "refuses to force a namespaced tool" do
      tools = ResponsesSpec.tools(tool("lookup", namespace: "crm"))

      expect_raises(CrystalLLM::Error, /namespaced tool lookup cannot be forced/) do
        ResponsesSpec.protocol.render_payload([user("hi")], tools: tools, temperature: nil,
          model: ResponsesSpec.model, tool_prefs: j(%({"choice": "lookup"})).as_h)
      end
    end

    it "sends no tools and no choice when the request has none" do
      payload = JSON::Any.new(ResponsesSpec.protocol.render_payload([user("hi")], tools: ResponsesSpec.tools,
        temperature: nil, model: ResponsesSpec.model, tool_prefs: j(%({"choice": "required"})).as_h))

      payload.as_h.has_key?("tools").should be_false
      payload.as_h.has_key?("tool_choice").should be_false
    end
  end

  describe "#apply_tool_search" do
    it "does not add the tool_search tool when nothing is deferred" do
      rendered = render(ResponsesSpec.tools(tool("a")))["tools"]

      rendered.as_a.map(&.["type"]).should eq(%w[function])
    end

    it "adds the tool_search tool once when any function is deferred" do
      rendered = render(ResponsesSpec.tools(tool("a"), tool("b", deferred: true)))["tools"]

      rendered.as_a.last.should eq(j(%({"type": "tool_search"})))
      rendered.as_a.count { |entry| entry["type"] == "tool_search" }.should eq(1)
    end

    it "adds the tool_search tool for a function deferred inside a namespace" do
      rendered = render(ResponsesSpec.tools(tool("lookup", namespace: "crm", deferred: true)))["tools"]

      rendered.as_a.map(&.["type"]).should eq(%w[namespace tool_search])
    end

    it "does not add a second tool_search when one is configured" do
      tools = ResponsesSpec.tools(tool("weather_lookup", deferred: true), tool("current_time"))
      entries = [{"raw" => j(%({"type": "tool_search"}))}]

      rendered = render(tools, provider_tools: entries)["tools"]

      rendered.as_a.count { |entry| entry["type"] == "tool_search" }.should eq(1)
      rendered.as_a.find! { |entry| entry["name"]? == "weather_lookup" }["defer_loading"].should eq(true)
      rendered.as_a.find! { |entry| entry["name"]? == "current_time" }.as_h.has_key?("defer_loading").should be_false
    end

    it "leaves a payload without input alone" do
      payload = j(%({"model": "m"})).as_h

      ResponsesSpec.protocol.tool_search(payload).should eq(payload)
    end
  end

  describe "tool-search parsing" do
    output = %([
      {"type": "tool_search_call", "id": "ts_1"},
      {"type": "tool_search_output", "tools": [{"name": "weather_lookup"}, {"name": "stock_price"}]},
      {"type": "function_call", "call_id": "c1", "name": "weather_lookup", "arguments": "{}"}
    ])

    it "keeps the raw output on the parsed Message for replay" do
      message = ResponsesSpec.parse(j(%({"output": #{output}, "model": "gpt-5.4", "status": "completed",
                                         "usage": {}})))

      message.raw_content.should eq(j(output))
      message.server_tool_calls.map(&.type).should eq(%w[tool_search_call tool_search_output])
    end
  end

  describe "a function call the model reached through tool search" do
    call = %({"type": "function_call", "call_id": "c1", "name": "weather_lookup", "arguments": "{}",
              "namespace": "weather_lookup"})
    parse = ->(output : String) do
      ResponsesSpec.parse(j(%({"output": #{output}, "model": "gpt-5.4", "status": "completed", "usage": {}})))
    end

    it "keeps the raw output, so the namespace the API assigned is replayed with the call" do
      message = parse.call("[#{call}]")

      message.raw_content.should eq(j("[#{call}]"))
      message.tool_calls["c1"].not_nil!.namespace.should eq("weather_lookup")
      ResponsesSpec.protocol.render_assistant_items(message).should eq(j("[#{call}]").as_a)
    end

    it "leaves an ordinary function call to the plain replay" do
      message = parse.call(j(call).as_h.reject("namespace").to_json.try { |item| "[#{item}]" })

      message.raw_content.should be_nil
      ResponsesSpec.protocol.render_function_call_items(message.tool_calls).first.as_h.has_key?("namespace")
        .should be_false
    end

    it "hands the call to the function declared outside any namespace" do
      protocol = ResponsesSpec.protocol
      message = parse.call("[#{call}]")
      tools = ResponsesSpec.tools(tool("weather_lookup", deferred: true))

      restored = protocol.restore_namespaces(message, tools).tool_calls["c1"].not_nil!

      restored.name.should eq("weather_lookup")
      restored.namespace.should be_nil
      protocol.searched_tool_namespace?(message.tool_calls["c1"].not_nil!, tools).should be_true
    end

    it "keeps the namespace of a call the tools themselves declare" do
      protocol = ResponsesSpec.protocol
      declared = CrystalLLM::ToolCall.new(id: "c1", name: "lookup", namespace: "crm")
      same_name = CrystalLLM::ToolCall.new(id: "c2", name: "lookup", namespace: "lookup")
      unknown = CrystalLLM::ToolCall.new(id: "c3", name: "missing", namespace: "missing")

      protocol.searched_tool_namespace?(declared, ResponsesSpec.tools(tool("lookup", namespace: "crm")))
        .should be_false
      protocol.searched_tool_namespace?(same_name, ResponsesSpec.tools(tool("lookup", namespace: "lookup")))
        .should be_false
      protocol.searched_tool_namespace?(unknown, ResponsesSpec.tools(tool("lookup"))).should be_false
    end

    it "sends a later request the call under the namespace tool search gave it" do
      call_message = CrystalLLM::Message.new(role: "assistant", content: "",
        tool_calls: {"c1" => CrystalLLM::ToolCall.new(id: "c1", name: "weather_lookup",
          arguments: {} of String => JSON::Any)})
      messages = [user("weather?"), call_message,
                  CrystalLLM::Message.new(role: "tool", content: "Sunny", tool_call_id: "c1")]

      deferred = render_payload(messages, tools: ResponsesSpec.tools(tool("weather_lookup", deferred: true)))
      plain = render_payload(messages, tools: ResponsesSpec.tools(tool("weather_lookup")))
      namespaced = render_payload(messages,
        tools: ResponsesSpec.tools(tool("weather_lookup", namespace: "crm", deferred: true)))

      deferred["input"][1].should eq(j(%({"type": "function_call", "call_id": "c1", "name": "weather_lookup",
                                          "namespace": "weather_lookup", "arguments": "{}"})))
      plain["input"][1].as_h.has_key?("namespace").should be_false
      namespaced["input"][1].as_h.has_key?("namespace").should be_false
      call_message.tool_calls["c1"].not_nil!.namespace.should be_nil
    end

    it "leaves the items a message replays from its raw content as they are" do
      raw = %([{"type": "function_call", "call_id": "c1", "name": "weather_lookup", "arguments": "{}"},
               {"type": "web_search_call", "id": "ws_1"}])
      message = CrystalLLM::Message.new(role: "assistant", content: "", raw_content: j(raw),
        tool_calls: {"c1" => CrystalLLM::ToolCall.new(id: "c1", name: "weather_lookup",
          arguments: {} of String => JSON::Any)})

      payload = render_payload([message], tools: ResponsesSpec.tools(tool("weather_lookup", deferred: true)))

      payload["input"].should eq(j(raw))
    end
  end

  describe "history replay of tool-search items through raw_content" do
    it "replays the items verbatim while the request still declares deferred tools" do
      types = ResponsesSpec.protocol.render_assistant_items(search_message).map(&.["type"])

      types.should eq(%w[tool_search_call tool_search_output function_call])
    end

    it "omits the search items when the request declares no search tool, keeping the namespaced call" do
      replayed(%([{"type": "function", "name": "a"}])).should eq([j(SEARCH_ITEMS).as_a.last])
    end

    it "keeps the search items while a deferred tool or the tool_search tool is declared" do
      replayed(%([{"type": "function", "name": "a", "defer_loading": true}])).size.should eq(3)
      replayed(%([{"type": "tool_search"}])).size.should eq(3)
    end

    it "omits the search items from a rendered request that declares no search tool" do
      rendered = render(ResponsesSpec.tools(tool("a")), [user("hi"), search_message])

      rendered["input"].as_a.map { |item| item["type"]? || item["role"] }.should eq(%w[user function_call])
    end
  end

  describe "provider tools" do
    it "maps the portable names onto the tools of the API" do
      entries = provider_tools(:web_search, :file_search, :code_execution, :code_interpreter, :image_generation)

      rendered = render(ResponsesSpec.tools, provider_tools: entries)["tools"]

      rendered.should eq(j(%([
        {"type": "web_search"}, {"type": "file_search"},
        {"type": "code_interpreter", "container": {"type": "auto"}},
        {"type": "code_interpreter", "container": {"type": "auto"}},
        {"type": "image_generation"}
      ])))
    end

    it "maps portable MCP names while retaining provider options" do
      entries = provider_tools(mcp: {name: "docs", url: "https://example.test/mcp", require_approval: "always"})

      rendered = render(ResponsesSpec.tools, provider_tools: entries)["tools"]

      rendered.should eq(j(%([{"type": "mcp", "require_approval": "always", "server_url": "https://example.test/mcp",
                               "server_label": "docs"}])))
    end

    it "joins provider tools to the function tools of the request" do
      rendered = render(ResponsesSpec.tools(tool("weather")), provider_tools: provider_tools(:web_search))["tools"]

      rendered.as_a.map(&.["type"]).should eq(%w[function web_search])
    end

    it "asks OpenAI for the sources of a web search" do
      [provider_tools(:web_search), [{"raw" => j(%({"type": "web_search_preview"}))}]].each do |entries|
        payload = render(ResponsesSpec.tools, provider_tools: entries)

        payload["include"].should eq(j(%(["web_search_call.action.sources"])))
      end
    end

    it "asks for no sources without a web search, or on a service that has no such include value" do
      other = ResponsesSpec.plain_protocol
      without = render(ResponsesSpec.tools, provider_tools: provider_tools(:file_search))
      elsewhere = other.render([user("hi")], tools: ResponsesSpec.tools, temperature: nil,
        provider_tools: provider_tools(:web_search))

      without.as_h.has_key?("include").should be_false
      elsewhere["include"].should eq(j(%(["reasoning.encrypted_content"])))
      other.web_search_sources?.should be_false
      ResponsesSpec.protocol.web_search_sources?.should be_true
    end

    it "searches deferred tools itself" do
      ResponsesSpec.protocol.tool_search?.should be_true
      ResponsesSpec.protocol.server_tool_aliases.not_nil!.keys
        .should eq(%w[web_search file_search code_execution code_interpreter image_generation mcp])
    end
  end
end
