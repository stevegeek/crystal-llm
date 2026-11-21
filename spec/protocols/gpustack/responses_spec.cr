# ported from spec/ruby_llm/protocols/gpustack/responses_spec.rb @ ruby_llm 2.2.3
#
# ruby_llm drives these through a Chat on the Responses protocol; here the
# provider completes the messages a chat would send, with the provider
# tools a chat's `with_provider_tools` would hand it.
require "../../spec_helper"
require "../../support/compatible_providers"

private alias Entries = Array(CrystalLLM::Tools::ProviderTools::Entry)

private CALL = %({"type": "mcp_call", "id": "mcp_1", "name": "python", "server_label": "python",
                  "status": "completed", "arguments": "{\\"code\\":\\"print(2+2)\\"}", "output": "4"})

private def completion : FakeLLM::Reply
  FakeLLM::Reply.new(body: %({"model": "qwen3", "status": "completed",
    "output": [#{CALL}, {"type": "message", "role": "assistant", "content": [{"type": "output_text", "text": "4"}]}],
    "usage": {"input_tokens": 20, "output_tokens": 5, "input_tokens_details": {"cached_tokens": 4}}}))
end

private def tools(*names, **with_options) : Entries
  CrystalLLM::Tools::ProviderTools.normalize(names.to_a, with_options)
end

private def mcp(text : String) : Entries
  tools(mcp: JSON.parse(text))
end

private def provider(base : String = "https://gpu.example.test") : CrystalLLM::Providers::GPUStack
  GPUStackSpec.provider(GPUStackSpec.proxy(base), key: "isolated-key")
end

private def protocol : CrystalLLM::Protocols::GPUStack::Responses
  CrystalLLM::Protocols::GPUStack::Responses.new(provider, GPUStackSpec.model)
end

private def ask(provider : CrystalLLM::Provider, entries : Entries,
                messages : Array(CrystalLLM::Message) = [CompatSpec.user("Use the tool.")]) : CrystalLLM::Message
  provider.complete(messages, tools: CompatSpec.tools, temperature: nil, model: GPUStackSpec.model,
    protocol: "responses", provider_tools: entries)
end

# The tools each request sent.
private def sent_tools(requests : Array(TransportSpec::Request)) : Array(JSON::Any)
  requests.map { |request| CompatSpec.body(request)["tools"] }
end

# Expects *entries* to be refused before anything is sent.
private def expect_refused(entries : Entries, message : Regex) : Nil
  expect_raises(ArgumentError, message) do
    protocol.render([CompatSpec.user("Use the tool.")], tools: CompatSpec.tools, temperature: nil,
      provider_tools: entries)
  end
end

describe CrystalLLM::Protocols::GPUStack::Responses do
  it "sends configured MCP labels and preserves complete calls, usage, and multi-turn replay" do
    CompatSpec.with_server(completion) do |base, requests|
      entries = mcp(%({"name": "code_interpreter", "require_approval": "never"}))
      question = CompatSpec.user("Calculate 2+2.")

      result = ask(provider(base), entries, [question])

      requests.first.resource.should eq("/cluster/model/proxy/42/v1/responses")
      requests.first.headers["Authorization"].should eq("Bearer isolated-key")
      sent_tools(requests).first.should eq(JSON.parse(
        %([{"type": "mcp", "server_label": "code_interpreter", "require_approval": "never"}])))
      call = result.server_tool_calls.first
      {call.name, call.result, call.id}.should eq({"python", JSON::Any.new("4"), "mcp_1"})
      {result.tokens.input, result.tokens.cache_read, result.tokens.output}.should eq({16, 4, 5})
      result.content.should eq("4")
      result.finish_reason.should eq("stop")

      ask(provider(base), entries, [question, result, CompatSpec.user("Repeat the answer.")])

      input = CompatSpec.body(requests.last)["input"].as_a
      input.should contain(JSON.parse(%({"type": "function_call", "call_id": "mcp_1", "name": "python",
                                         "arguments": "{\\"code\\":\\"print(2+2)\\"}"})))
      input.should contain(JSON.parse(%({"type": "function_call_output", "call_id": "mcp_1", "output": "4"})))
      input.none? { |item| item["type"]? == "mcp_call" }.should be_true
      result.raw_content.not_nil!.as_a.first.should eq(JSON.parse(CALL))
      requests.size.should eq(2)
    end
  end

  it "retains incomplete Harmony tool records without inventing results or replaying unsupported item types" do
    raw = JSON.parse(%([{"type": "web_search_call", "id": "ws_1", "status": "completed",
                         "action": {"type": "search", "query": "cursor:Ruby"}},
                        {"type": "mcp_call", "name": "exec", "id": "mcp_2", "arguments": "{}", "output": null}]))
    message = CrystalLLM::Message.new(role: "assistant", content: "Ruby", raw_content: raw)

    rendered = protocol.render_assistant_items(message)

    rendered.map(&.["role"]).should eq(%w[assistant assistant])
    rendered.map { |item| JSON.parse(item["content"][0]["text"].as_s) }.should eq(raw.as_a)
    message.raw_content.should eq(raw)
    parsed = protocol.parse_completion_body(JSON.parse({output: raw}.to_json), raw: nil).not_nil!
    parsed.server_tool_calls.map(&.result).should eq([nil, nil])
  end

  it "reads actual Harmony reasoning content when the provider has no summary" do
    body = JSON.parse(%({"output": [{"type": "reasoning", "summary": [],
                                     "content": [{"type": "reasoning_text", "text": "I can calculate this."}]}]}))

    protocol.parse_completion_body(body, raw: nil).not_nil!.thinking.not_nil!.text.should eq("I can calculate this.")
  end

  it "passes documented browser subtool filters to the configured server" do
    CompatSpec.with_server(completion) do |base, requests|
      ask(provider(base), mcp(%({"name": "web_search_preview", "allowed_tools": ["search"],
                                 "require_approval": "never"})))

      sent_tools(requests).first[0].should eq(JSON.parse(%({"type": "mcp", "server_label": "web_search_preview",
                                                            "allowed_tools": ["search"], "require_approval": "never"})))
    end
  end

  it "maps portable server tools to only their configured vLLM namespace and subtools" do
    expected = {
      "web_search"     => %({"server_label": "web_search_preview", "allowed_tools": ["search"]}),
      "web_fetch"      => %({"server_label": "web_search_preview", "allowed_tools": ["open"]}),
      "code_execution" => %({"server_label": "code_interpreter"}),
    }
    expected.each do |name, settings|
      CompatSpec.with_server(completion) do |base, requests|
        entries = CrystalLLM::Tools::ProviderTools.normalize([] of String, {name => {require_approval: "never"}})

        response = ask(provider(base), entries)

        response.server_tool_calls.first.result.should eq("4")
        tool = {"type" => JSON::Any.new("mcp"), "require_approval" => JSON::Any.new("never")}
          .merge(JSON.parse(settings).as_h)
        sent_tools(requests).should eq([JSON::Any.new([JSON::Any.new(tool)])])
      end
    end
  end

  it "combines search and fetch filters so vLLM cannot overwrite one with the other" do
    CompatSpec.with_server(completion) do |base, requests|
      ask(provider(base), tools(web_search: {require_approval: "never"}, web_fetch: {require_approval: "never"}))

      sent_tools(requests).should eq([JSON.parse(%([{"type": "mcp", "server_label": "web_search_preview",
                                                     "allowed_tools": ["search", "open"],
                                                     "require_approval": "never"}]))])
    end
  end

  it "rejects alias options that would broaden or change the requested operation" do
    options = [%({}), %({"require_approval": "always"}), %({"require_approval": "never", "allowed_tools": ["*"]}),
               %({"require_approval": "never", "url": "https://example.test/mcp"}),
               %({"require_approval": "never", "name": "container"})]
    %w[web_search web_fetch code_execution].each do |name|
      options.each do |option|
        entries = CrystalLLM::Tools::ProviderTools.normalize([] of String, {name => JSON.parse(option)})

        expect_refused(entries, /GPUStack/)
      end
    end
  end

  it "rejects duplicate server settings that cannot preserve the explicit filters" do
    settings = [%({"allowed_tools": null}), %({"allowed_tools": ["*"]}),
                %({"allowed_tools": {"tool_names": ["open"]}}),
                %({"allowed_tools": ["open"], "server_description": "A different browser"})]
    settings.each do |options|
      server = {"name" => JSON::Any.new("web_search_preview"), "require_approval" => JSON::Any.new("never")}
        .merge(JSON.parse(options).as_h)

      expect_refused(tools(web_search: {require_approval: "never"}, mcp: server),
        /one entry with explicit tool names/)
    end
  end

  it "rejects approval modes, per-request servers, and ignored read-only filters before HTTP" do
    invalid = [%({"name": "code_interpreter"}),
               %({"name": "code_interpreter", "require_approval": "always"}),
               %({"name": "code_interpreter", "require_approval": "never", "url": "https://example.test/mcp"}),
               %({"name": "code_interpreter", "require_approval": "never", "connector_id": "connector"}),
               %({"name": "code_interpreter", "require_approval": "never", "allowed_tools": {"read_only": true}}),
               %({"name": "unknown", "require_approval": "never"})]
    invalid.each { |options| expect_refused(mcp(options), /GPUStack|vLLM/) }
  end

  it "requires explicit execution consent and keeps ordinary chat on Chat Completions" do
    expect_refused(tools(:web_search), /explicit require_approval/)
    model = GPUStackSpec.model

    provider.spec_resolve_protocol(nil, model).should eq(CrystalLLM::Providers::GPUStack::ChatCompletions)
    responses = CrystalLLM::Providers::GPUStack.new(GPUStackSpec.config(GPUStackSpec.proxy("https://gpu.example.test"))
      .tap(&.gpustack_protocol=("responses")))
    responses.spec_resolve_protocol(nil, model).should eq(CrystalLLM::Protocols::GPUStack::Responses)
    responses.spec_resolve_protocol(nil, model, CrystalLLM::Provider::Request.new(operation: "transcribe"))
      .should eq(CrystalLLM::Providers::GPUStack::ChatCompletions)
  end
end
