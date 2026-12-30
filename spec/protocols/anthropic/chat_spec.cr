# ported from spec/ruby_llm/protocols/anthropic/chat_spec.rb @ ruby_llm 2.3.0
#
# ruby_llm calls the helpers on the `Chat` module or on an allocated
# protocol. Here they are called on a protocol built for the Anthropic
# provider, and rendered payloads are compared as JSON.
require "../anthropic_helper"

private def j(text : String) : JSON::Any
  AnthropicSpec.j(text)
end

private def protocol
  AnthropicSpec.protocol
end

private def user(content : String?, **options) : CrystalLLM::Message
  AnthropicSpec.user(content, **options)
end

# Fails the example that runs it, by the count it keeps.
private class UnrunnableWeather < CrystalLLM::Tool
  description "Returns the weather in a city"
  parameter :city, description: "City name"

  getter runs = 0

  def self.tool_name : String
    "weather"
  end

  def execute(city : String)
    @runs += 1
    "ran for #{city}"
  end
end

# A turn of the Anthropic provider that kept *raw_content*, its blocks.
private def native_answer(raw_content : String) : CrystalLLM::Message
  CrystalLLM::Provider.register(:anthropic, CrystalLLM::Providers::Anthropic)
  content = j(raw_content).as_a.compact_map(&.["text"]?.try(&.as_s)).join
  AnthropicSpec.assistant(content, provider: "anthropic", raw_content: j(raw_content))
end

private def blocks(text : String) : Array(JSON::Any)
  j(text).as_a
end

private EFFORTS = %({"type": "effort", "values": ["low", "medium", "high", "xhigh", "max"]})
private BUDGET  = %({"type": "budget_tokens", "min": 1024})

private def thinking(**options) : CrystalLLM::Thinking::Config
  CrystalLLM::Thinking::Config.new(**options)
end

private def render_thinking(model_id : String, config : CrystalLLM::Thinking::Config?, *,
                            reasoning_options : String = "[]", schema : String? = nil,
                            max_output_tokens : Int64? = nil) : JSON::Any
  model = AnthropicSpec.model(model_id, reasoning_options: reasoning_options)
  AnthropicSpec.render([user("Hello")], model: model, thinking: config, schema: schema.try { |text| j(text).as_h },
    max_output_tokens: max_output_tokens)
end

private def render_off(model_id : String,
                       config : CrystalLLM::Thinking::Config = thinking(enabled: false)) : JSON::Any
  render_thinking(model_id, config, reasoning_options: "[#{EFFORTS}]")
end

private def answer(thinking : CrystalLLM::Thinking?, **options) : CrystalLLM::Message
  AnthropicSpec.claude_answer(thinking, **options)
end

private def block_types(message : Hash(String, JSON::Any)) : Array(String)
  message["content"].as_a.map(&.["type"].as_s)
end

describe CrystalLLM::Protocols::Anthropic::Chat do
  describe "#parse_completion_body" do
    it "normalizes stop_reason into finish_reason" do
      message = AnthropicSpec.parse(
        AnthropicSpec.body(%([{"type": "text", "text": "Hello"}]), stop_reason: "max_tokens"))

      message.finish_reason.should eq("max_tokens")
    end

    it "leaves the finish_reason empty when the response has no stop_reason" do
      protocol.normalize_finish_reason(nil).should be_nil
    end

    it "maps every stop reason, and passes an unknown one through in lower case" do
      {"end_turn" => "stop", "stop_sequence" => "stop", "model_context_window_exceeded" => "max_tokens",
       "tool_use" => "tool_calls", "refusal" => "content_filter", "PAUSE_TURN" => "pause_turn"}.each do |reason, expected|
        protocol.normalize_finish_reason(reason).should eq(expected)
      end
    end

    it "reads the answer from text blocks only" do
      message = AnthropicSpec.parse(AnthropicSpec.body(
        %([{"type": "thinking", "thinking": "Hmm", "text": "Hmm"}, {"type": "text", "text": "Hello"}])))

      message.content.should eq("Hello")
      message.thinking.not_nil!.text.should eq("Hmm")
      message.role.should eq("assistant")
      message.model.should eq("claude-sonnet-4-5")
    end

    it "identifies a server tool result by the call it answers" do
      message = AnthropicSpec.parse(AnthropicSpec.body(%([
        {"type": "server_tool_use", "id": "srv_1", "name": "web_search", "input": {}},
        {"type": "web_search_tool_result", "tool_use_id": "srv_1", "content": []}
      ])))

      message.server_tool_calls.map(&.id).should eq(%w[srv_1 srv_1])
      message.raw_content.not_nil!.as_a.size.should eq(2)
    end

    it "reads thinking tokens from each place a response reports them" do
      [
        %({"output_tokens_details": {"thinking_tokens": 7}}),
        %({"output_tokens_details": {"reasoning_tokens": 7}}),
        %({"thinking_tokens": 7}),
        %({"reasoning_tokens": 7}),
      ].each do |usage|
        AnthropicSpec.parse(AnthropicSpec.body("[]", usage: usage)).tokens.thinking.should eq(7)
      end
    end

    it "captures cache usage metrics on the message" do
      message = AnthropicSpec.parse(AnthropicSpec.body(%([{"type": "text", "text": "Hi!"}]),
        usage: %({"input_tokens": 42, "output_tokens": 5, "cache_read_input_tokens": 21,
                  "cache_creation_input_tokens": 7})))

      message.tokens.input.should eq(42)
      message.tokens.output.should eq(5)
      message.tokens.cache_read.should eq(21)
      message.tokens.cache_write.should eq(7)
    end

    it "splits cache writes by lifetime so one-hour writes are priced as such" do
      CrystalLLM::Provider.register :anthropic, CrystalLLM::Providers::Anthropic
      message = AnthropicSpec.parse(AnthropicSpec.body(%([{"type": "text", "text": "Hi!"}]),
        model: "claude-sonnet-4-6",
        usage: %({"input_tokens": 3, "output_tokens": 5, "cache_creation_input_tokens": 100000,
                  "cache_creation": {"ephemeral_5m_input_tokens": 0, "ephemeral_1h_input_tokens": 100000}})))

      message.tokens.cache_write.should eq(100_000)
      message.tokens.cache_write_by_ttl.should eq({"1h" => 100_000})
      message.cost.cache_write.not_nil!.should be_close(0.6, 0.0000001)
    end

    it "sums a cache write breakdown when the total is missing" do
      message = AnthropicSpec.parse(AnthropicSpec.body("[]",
        usage: %({"cache_creation": {"ephemeral_5m_input_tokens": 4, "ephemeral_1h_input_tokens": 6}})))

      message.tokens.cache_write.should eq(10)
    end

    it "parses tool_use blocks into tool calls keyed by the provider's id" do
      message = AnthropicSpec.parse(AnthropicSpec.body(%([
        {"type": "text", "text": "Let me check."},
        {"type": "tool_use", "id": "toolu_1", "name": "weather", "input": {"city": "Rome"}},
        {"type": "tool_use", "id": "toolu_2", "name": "click", "input": {}, "toolset_name": "browser"}
      ]), stop_reason: "tool_use"))

      message.finish_reason.should eq("tool_calls")
      message.tool_calls.keys.should eq(%w[toolu_1 toolu_2])
      message.tool_calls["toolu_1"].not_nil!.arguments.should eq({"city" => JSON::Any.new("Rome")})
      message.tool_calls["toolu_2"].not_nil!.namespace.should eq("browser")
      message.raw_content.should be_nil
    end

    it "keeps the thinking blocks of a response to replay them" do
      message = AnthropicSpec.parse(AnthropicSpec.body(%([
        {"type": "thinking", "thinking": "why", "signature": "sig"},
        {"type": "redacted_thinking", "data": "blob"},
        {"type": "text", "text": "hi"}
      ])))

      message.thinking.not_nil!.signature.should eq("sig")
      message.raw_reasoning.should eq(j(%({"anthropic": [
        {"type": "thinking", "thinking": "why", "signature": "sig"},
        {"type": "redacted_thinking", "data": "blob"}
      ]})))
    end

    it "reads the usage of server tools and the citations of text blocks" do
      message = AnthropicSpec.parse(AnthropicSpec.body(%([
        {"type": "text", "text": "Ruby "},
        {"type": "text", "text": "is fun", "citations": [
          {"type": "web_search_result_location", "url": "https://example.com", "title": "Example",
           "cited_text": "Ruby is fun"}
        ]}
      ]), usage: %({"server_tool_use": {"web_search_requests": 2}})))

      message.content.should eq("Ruby is fun")
      message.tokens.server_tool_use.should eq({"web_search_requests" => 2})
      citation = message.citations.first
      {citation.url, citation.title, citation.cited_text, citation.text}.should eq(
        {"https://example.com", "Example", "Ruby is fun", "is fun"})
      {citation.start_index, citation.end_index}.should eq({5, 11})
    end
  end

  describe "a response that never matched its schema" do
    call = %({"type": "tool_use", "id": "toolu_1", "name": "weather", "input": {"city": "Rome"}})
    search = %({"type": "server_tool_use", "id": "srv_1", "name": "web_search", "input": {}})
    text = %({"type": "text", "text": "{\\"city\\":"})

    it "keeps the stop reason as its own finish reason" do
      CrystalLLM::Protocols::Anthropic::Chat::FINISH_REASONS["schema_enforcement_failed"].should eq(
        "schema_enforcement_failed")
    end

    it "drops the tool calls and keeps the rest" do
      message = AnthropicSpec.parse(AnthropicSpec.body("[#{search}, #{text}, #{call}]",
        stop_reason: "schema_enforcement_failed"))

      message.finish_reason.should eq("schema_enforcement_failed")
      message.tool_calls.should be_empty
      message.content.should eq(%({"city":))
      message.raw_content.should eq(j("[#{search}, #{text}]"))
    end

    it "keeps the tool calls of any other response" do
      message = AnthropicSpec.parse(AnthropicSpec.body("[#{call}]", stop_reason: "tool_use"))

      message.tool_calls.values.map(&.name).should eq(%w[weather])
    end

    it "runs none of the tool calls" do
      reply = FakeLLM.json(AnthropicSpec.body("[#{call}]", stop_reason: "schema_enforcement_failed"))
      AnthropicSpec.with_chat(reply) do |chat, requests|
        tool = UnrunnableWeather.new

        chat.with_tools(tool).ask("Weather in Rome?").finish_reason.should eq("schema_enforcement_failed")
        tool.runs.should eq(0)
        requests.size.should eq(1)
      end
    end
  end

  describe ".parse_answer_text" do
    search = %({"type": "server_tool_use", "id": "srv_1", "name": "web_search", "input": {}})
    result = %({"type": "web_search_tool_result", "tool_use_id": "srv_1", "content": []})

    it "reads the last text block of a turn that ran server tools" do
      reply = native_answer(%([{"type": "text", "text": "Searching."}, #{search}, #{result},
        {"type": "text", "text": "{\\"version\\":\\"4.0\\"}"}]))

      CrystalLLM::Protocols::Anthropic.parse_answer_text(reply).should eq(%({"version":"4.0"}))
      reply.parsed.should eq(j(%({"version": "4.0"})))
    end

    it "reads a turn without server tools whole" do
      reply = native_answer(%([{"type": "text", "text": "{\\"version\\":"}, {"type": "text", "text": "\\"4.0\\"}"}]))

      CrystalLLM::Protocols::Anthropic.parse_answer_text(reply).should be_nil
      reply.parsed.should eq(j(%({"version": "4.0"})))
    end

    it "has no answer for a turn whose server tools left no text" do
      CrystalLLM::Protocols::Anthropic.parse_answer_text(native_answer("[#{search}, #{result}]")).should be_nil
    end

    it "leaves the content of another protocol alone" do
      reply = AnthropicSpec.assistant("{}", raw_content: j(%([{"text": "{}"}])))

      CrystalLLM::Protocols::Anthropic.parse_answer_text(reply).should be_nil
    end
  end

  describe "#parse_citation" do
    it "accepts URL schemes regardless of case" do
      citation = protocol.parse_citation(j(%({"url": "HTTPS://example.com/source"})))

      citation.url.should eq("HTTPS://example.com/source")
    end

    it "turns the exclusive end page into the last cited page" do
      citation = CrystalLLM::Protocols::Anthropic::Chat.parse_citation(
        j(%({"start_page_number": 2, "end_page_number": 4})))

      {citation.start_page, citation.end_page}.should eq({2, 3})
    end

    it "keeps the source of a search result that is not a web URL as its source_id" do
      citation = protocol.parse_citation(j(%({"type": "search_result_location", "source": "gid://app/Document/42",
        "title": "Q4 Report", "cited_text": "Revenue grew 12%.", "search_result_index": 0})))

      {citation.url, citation.source_id, citation.source_index}.should eq({nil, "gid://app/Document/42", 0})
    end

    it "reports a web URL search result source as both url and source_id" do
      citation = protocol.parse_citation(
        j(%({"type": "search_result_location", "source": "https://example.com/q4", "title": "Q4 Report"})))

      {citation.url, citation.source_id}.should eq({"https://example.com/q4", "https://example.com/q4"})
    end
  end

  describe "#build_system_content" do
    it "returns an empty array when no system messages are present" do
      protocol.build_system_content([] of CrystalLLM::Message).should be_empty
    end

    it "returns a single text block for one system message" do
      result = protocol.build_system_content([AnthropicSpec.system("Solo system prompt.")])

      result.should eq(blocks(%([{"type": "text", "text": "Solo system prompt."}])))
    end

    it "returns both text blocks when multiple system messages are passed, without a warning" do
      result = [] of JSON::Any
      log = capture_log do
        result = protocol.build_system_content(
          [AnthropicSpec.system("Static prompt."), AnthropicSpec.system("Per-session context.")])
      end

      result.should eq(blocks(%([{"type": "text", "text": "Static prompt."},
                                 {"type": "text", "text": "Per-session context."}])))
      log.should_not contain("WARN")
    end

    it "adds cache_control to a system message marked as a cache boundary" do
      result = protocol.build_system_content([AnthropicSpec.system("Stable instructions").cache_until_here])

      result.should eq(blocks(%([{"type": "text", "text": "Stable instructions",
                                  "cache_control": {"type": "ephemeral"}}])))
    end

    it "uses configured cache_control for a system cache boundary" do
      result = protocol.build_system_content([AnthropicSpec.system("Stable instructions").cache_until_here],
        caching: j(%({"ttl": "1h"})).as_h)

      result[0]["cache_control"].should eq(j(%({"type": "ephemeral", "ttl": "1h"})))
    end

    it "uses the lifetime of the boundary itself over the configured one" do
      message = AnthropicSpec.system("Stable instructions").cache_until_here(ttl: 300)
      result = protocol.build_system_content([message], caching: j(%({"ttl": "1h"})).as_h)

      result[0]["cache_control"].should eq(j(%({"type": "ephemeral", "ttl": "5m"})))
    end
  end

  describe "#render_messages" do
    it "drops a turn that rendered no content blocks" do
      messages = [user("Hello"), AnthropicSpec.assistant(""), user("Still there?")]

      JSON.parse(protocol.render_messages(messages).to_json).should eq(j(%([
        {"role": "user", "content": [{"type": "text", "text": "Hello"}]},
        {"role": "user", "content": [{"type": "text", "text": "Still there?"}]}
      ])))
    end

    it "adds cache_control to a tool result marked as a cache boundary" do
      message = AnthropicSpec.tool_result("result", "tool_1").cache_until_here

      rendered = protocol.render_messages([message], caching: j(%({"ttl": "1h"})).as_h)

      rendered.first["content"].as_a.last["cache_control"].should eq(j(%({"type": "ephemeral", "ttl": "1h"})))
    end

    it "makes the documents a tool returns citable only when citations are on" do
      files = %w[sample.pdf ruby.txt].map { |name| AnthropicSpec.fixture(name) }
      message = AnthropicSpec.tool_result("Found it", "tool_1", attachments: files)
      attachment_blocks = ->(citations : Bool) do
        tool_result = protocol.render_messages([message], citations: citations).first["content"].as_a.first
        tool_result["content"].as_a.skip(1).map(&.as_h.select("type", "title", "citations"))
      end

      attachment_blocks.call(true).should eq([
        j(%({"type": "document", "title": "sample.pdf", "citations": {"enabled": true}})).as_h,
        j(%({"type": "document", "title": "ruby.txt", "citations": {"enabled": true}})).as_h,
      ])
      attachment_blocks.call(false).should eq([j(%({"type": "document"})).as_h, j(%({"type": "text"})).as_h])
    end

    it "names the toolset of a namespaced call's result, and reports its error" do
      call = AnthropicSpec.tool_call("tool_1", "click", namespace: "browser")
      messages = [
        AnthropicSpec.assistant("", tool_calls: {"tool_1" => call}),
        AnthropicSpec.tool_result(%({"error": "No such element"}), "tool_1"),
      ]

      result = protocol.render_messages(messages).last["content"].as_a.first

      result.should eq(j(%({"type": "tool_result", "tool_use_id": "tool_1", "toolset_name": "browser",
        "is_error": true, "content": [{"type": "text", "text": "No such element"}]})))
    end
  end

  describe "#apply_files_beta" do
    it "adds the Files API beta when a message references an uploaded file" do
      file = CrystalLLM::UploadedFile.new(id: "file_123", filename: "proposal.pdf", mime_type: "application/pdf")
      message = user("Summarize this", attachments: [file])
      payload = protocol.json(messages: protocol.render_messages([message]))

      protocol.apply_files_beta(AnthropicSpec::Headers.new, payload).should eq(
        {"anthropic-beta" => "files-api-2025-04-14"})
    end

    it "leaves the headers alone without a file reference" do
      payload = j(%({"messages": [{"role": "user", "content": [{"type": "text", "text": "Hello"}]}]})).as_h

      protocol.apply_files_beta(AnthropicSpec::Headers.new, payload).should be_empty
    end

    it "adds the Files API beta when the instructions reference an uploaded file" do
      file = CrystalLLM::UploadedFile.new(id: "file_123", filename: "policy.pdf", mime_type: "application/pdf")
      instructions = AnthropicSpec.system("Follow this policy", attachments: [file])
      payload = j(%({"messages": [{"role": "user", "content": [{"type": "text", "text": "Hello"}]}]})).as_h
      payload["system"] = JSON::Any.new(protocol.build_system_content([instructions]))

      protocol.apply_files_beta({"anthropic-beta" => "other-beta"}, payload).should eq(
        {"anthropic-beta" => "other-beta,files-api-2025-04-14"})
    end

    it "finds a file inside a tool result" do
      payload = j(%({"messages": [{"role": "user", "content": [{"type": "tool_result", "tool_use_id": "t",
        "content": [{"type": "document", "source": {"type": "file", "file_id": "f"}}]}]}]})).as_h

      protocol.apply_files_beta(AnthropicSpec::Headers.new, payload).should eq(
        {"anthropic-beta" => "files-api-2025-04-14"})
    end

    it "ignores a tool result with plain text" do
      payload = j(%({"messages": [{"role": "user", "content": [
        {"type": "tool_result", "tool_use_id": "t", "content": "ok"}]}]})).as_h

      protocol.apply_files_beta(AnthropicSpec::Headers.new, payload).should be_empty
    end
  end

  describe "beta headers" do
    it "folds every spelling of the header into one, without repeating a beta" do
      headers = {"Anthropic-Beta" => "a, b", "anthropic-beta" => "b,c", "X-Other" => "1"}

      protocol.canonical_beta_headers(headers).should eq({"X-Other" => "1", "anthropic-beta" => "a,b,c"})
      protocol.add_beta(headers, "c,d").should eq({"X-Other" => "1", "anthropic-beta" => "a,b,c,d"})
      protocol.apply_mcp_beta(AnthropicSpec::Headers.new).should eq({"anthropic-beta" => "mcp-client-2026-11-21"})
    end

    it "joins the betas of provider tools with the caller's" do
      merged = protocol.tool_headers({"anthropic-beta" => "mcp-client-2026-11-21", "x-tool" => "1"},
        {"Anthropic-Beta" => "mine", "x-tool" => "2"})

      merged.should eq({"anthropic-beta" => "mcp-client-2026-11-21,mine", "x-tool" => "2"})
      protocol.tool_headers({"x-tool" => "1"}, {"x-mine" => "2"}).should eq({"x-tool" => "1", "x-mine" => "2"})
    end
  end

  describe "#render_message" do
    it "leaves out blank text the model wrote beside a tool call or its reasoning" do
      thinking = j(%({"type": "thinking", "thinking": "hm", "signature": "sig"}))
      call = AnthropicSpec.tool_call("call_1", "weather")
      with_call = AnthropicSpec.assistant("\n\n", tool_calls: {"call_1" => call})
      with_reasoning = AnthropicSpec.assistant("\n", raw_reasoning: JSON::Any.new({"anthropic" => JSON::Any.new([thinking])}))

      block_types(protocol.render_message(with_call)).should eq(%w[tool_use])
      protocol.render_message(with_reasoning)["content"].as_a.should eq([thinking])
    end

    it "formats attachments before tool calls" do
      message = AnthropicSpec.assistant("Read this before calling the tool",
        attachments: [AnthropicSpec.fixture("ruby.txt")],
        tool_calls: {"tool_123" => AnthropicSpec.tool_call("tool_123", "test_tool", %({"arg1": "value1"}))})

      content = protocol.render_message(message)["content"].as_a

      content[0].should eq(j(%({"type": "text", "text": "Read this before calling the tool"})))
      content[1]["type"].should eq("text")
      content[1]["text"].as_s.should contain("<file name='ruby.txt' mime_type='text/plain'>")
      content[2].should eq(j(%({"type": "tool_use", "id": "tool_123", "name": "test_tool",
                                "input": {"arg1": "value1"}})))
    end

    it "does not send finish_reason back to the provider" do
      formatted = protocol.render_message(AnthropicSpec.assistant("Done", finish_reason: "MAX_TOKENS"))

      formatted.has_key?("finish_reason").should be_false
      formatted["content"].as_a.first.should eq(j(%({"type": "text", "text": "Done"})))
      formatted["role"].should eq("assistant")
    end

    it "adds cache_control to a user message marked as a cache boundary" do
      formatted = protocol.render_message(user("Long context").cache_until_here)

      formatted["content"].as_a.last["cache_control"].should eq(j(%({"type": "ephemeral"})))
    end

    it "adds cache_control to replayed provider blocks marked as a cache boundary" do
      raw_content = j(%([{"type": "server_tool_use", "id": "srv_1", "name": "web_search"},
                         {"type": "text", "text": "Found it"}]))
      message = AnthropicSpec.assistant("Found it", raw_content: raw_content).cache_until_here

      content = protocol.render_message(message)["content"].as_a

      content.first.as_h.has_key?("cache_control").should be_false
      content.last.should eq(j(%({"type": "text", "text": "Found it", "cache_control": {"type": "ephemeral"}})))
      raw_content.as_a.last.as_h.has_key?("cache_control").should be_false
    end

    it "replays the empty arguments of a malformed call in provider blocks" do
      raw_content = j(%([{"type": "tool_use", "id": "toolu_1", "name": "weather", "input": {"oops": 1}}]))
      call = CrystalLLM::ToolCall.new(id: "toolu_1", name: "weather", malformed_arguments: "[1]")
      message = AnthropicSpec.assistant("", raw_content: raw_content, tool_calls: {"toolu_1" => call})

      protocol.render_message(message)["content"].as_a.first["input"].should eq(j("{}"))
    end

    it "leaves cache boundaries unmarked when caching is turned off" do
      formatted = protocol.render_message(user("Long context").cache_until_here, caching: false)

      formatted["content"].as_a.last.as_h.has_key?("cache_control").should be_false
    end

    it "makes a document in a tool result citable when citations are on" do
      message = AnthropicSpec.tool_result("Found it", "tool_1", attachments: [AnthropicSpec.fixture("sample.pdf")])

      formatted = protocol.render_message(message, citations: true)

      formatted["content"].as_a.first["content"].as_a.last["citations"].should eq(j(%({"enabled": true})))
    end

    it "adds cache_control to the last tool call of a turn marked as a cache boundary" do
      message = answer(CrystalLLM::Thinking.new(text: "Look it up", signature: "sig"),
        tool_calls: {"tool_1" => AnthropicSpec.tool_call("tool_1", "lookup")})

      formatted = protocol.render_message(message.cache_until_here)

      block_types(formatted).should eq(%w[thinking text tool_use])
      formatted["content"].as_a.first.as_h.has_key?("cache_control").should be_false
      formatted["content"].as_a.last["id"].should eq("tool_1")
      formatted["content"].as_a.last["cache_control"].should eq(j(%({"type": "ephemeral"})))
    end
  end

  describe "#render_payload" do
    it "renders a request with its defaults" do
      payload = AnthropicSpec.render([AnthropicSpec.system("Be terse."), user("hi")], temperature: 0.2)

      payload.should eq(j(%({"model": "claude-sonnet-4-5",
        "messages": [{"role": "user", "content": [{"type": "text", "text": "hi"}]}],
        "stream": false, "max_tokens": 4096, "system": [{"type": "text", "text": "Be terse."}],
        "temperature": 0.2})))
    end

    it "takes max_tokens from the request, then from the model" do
      model = AnthropicSpec.model(max_output_tokens: 8192)

      AnthropicSpec.render([user("hi")], model: model, stream: true)["max_tokens"].should eq(8192)
      AnthropicSpec.render([user("hi")], model: model, max_output_tokens: 100_i64)["max_tokens"].should eq(100)
      AnthropicSpec.render([user("hi")], model: model, stream: true)["stream"].should eq(true)
    end

    it "groups consecutive tool results into a single user message" do
      tool_calls = {"tool_1" => AnthropicSpec.tool_call("tool_1", "inspect"),
                    "tool_2" => AnthropicSpec.tool_call("tool_2", "date_calculator")}
      messages = [
        user("Check the date"),
        AnthropicSpec.assistant("", tool_calls: tool_calls),
        AnthropicSpec.tool_result("Context inspected", "tool_1"),
        AnthropicSpec.tool_result("2026-07-21", "tool_2"),
      ]

      payload = AnthropicSpec.render(messages)

      payload["messages"].as_a.size.should eq(3)
      payload["messages"].as_a.last.should eq(j(%({"role": "user", "content": [
        {"type": "tool_result", "tool_use_id": "tool_1", "content": [{"type": "text", "text": "Context inspected"}]},
        {"type": "tool_result", "tool_use_id": "tool_2", "content": [{"type": "text", "text": "2026-07-21"}]}
      ]})))
    end

    describe "tool_choice" do
      render = ->(tool_prefs : String?) do
        AnthropicSpec.render([user("Weather?")], tools: AnthropicSpec.tools(AnthropicSpec.tool("weather", "Weather")),
          tool_prefs: tool_prefs.try { |text| j(text).as_h })
      end

      it "is sent when only the choice is set" do
        render.call(%({"choice": "required", "calls": null}))["tool_choice"].should eq(j(%({"type": "any"})))
      end

      it "is sent when only the number of calls is set" do
        render.call(%({"choice": null, "calls": "one"}))["tool_choice"].should eq(
          j(%({"type": "auto", "disable_parallel_tool_use": true})))
      end

      it "names a forced tool" do
        render.call(%({"choice": "weather", "calls": "many"}))["tool_choice"].should eq(
          j(%({"type": "tool", "name": "weather", "disable_parallel_tool_use": false})))
      end

      it "is left to the API default when neither is set" do
        render.call(%({"choice": null, "calls": null})).as_h.has_key?("tool_choice").should be_false
        render.call(nil).as_h.has_key?("tool_choice").should be_false
      end

      it "refuses to force a namespaced tool" do
        tools = AnthropicSpec.tools(AnthropicSpec.tool("click", namespace: "browser"))

        expect_raises(CrystalLLM::Error, /cannot be forced/) do
          AnthropicSpec.render([user("Go")], tools: tools, tool_prefs: j(%({"choice": "click"})).as_h)
        end
      end
    end

    it "adds top-level automatic cache_control when caching is enabled without explicit boundaries" do
      payload = AnthropicSpec.render([user("Hello there")], caching: j(%({"ttl": "1h"})).as_h)

      payload["cache_control"].should eq(j(%({"type": "ephemeral", "ttl": "1h"})))
    end

    it "renders a cache lifetime given in seconds, and none without one" do
      AnthropicSpec.render([user("Hi")], caching: j(%({"ttl": 300})).as_h)["cache_control"].should eq(
        j(%({"type": "ephemeral", "ttl": "5m"})))
      AnthropicSpec.render([user("Hi")], caching: AnthropicSpec::Payload.new)["cache_control"].should eq(
        j(%({"type": "ephemeral"})))
      AnthropicSpec.render([user("Hi")], caching: false).as_h.has_key?("cache_control").should be_false
    end

    it "adds top-level cache_control alongside an explicit system boundary" do
      messages = [AnthropicSpec.system("Stable instructions").cache_until_here, user("Latest question")]

      payload = AnthropicSpec.render(messages, caching: j(%({"ttl": "1h"})).as_h)

      payload["cache_control"].should eq(j(%({"type": "ephemeral", "ttl": "1h"})))
      payload["system"].as_a.last["cache_control"].should eq(j(%({"type": "ephemeral", "ttl": "1h"})))
    end

    it "rejects caching options it cannot render" do
      expect_raises(ArgumentError, /Anthropic prompt caching accepts :ttl, got :retention/) do
        AnthropicSpec.render([user("Hello there")], caching: j(%({"retention": "24h"})).as_h)
      end
      protocol.cache_names.should eq(%w[ttl])
    end

    it "includes output_config when schema is provided, without its strict keys" do
      schema = j(%({"name": "response", "strict": true,
        "schema": {"type": "object", "strict": true, "properties": {"name": {"type": "string"}}}})).as_h

      payload = AnthropicSpec.render([user("Hello")], schema: schema)

      payload["output_config"].should eq(j(%({"format": {"type": "json_schema",
        "schema": {"type": "object", "properties": {"name": {"type": "string"}}}}})))
    end

    it "does not include output_config when schema is nil" do
      AnthropicSpec.render([user("Hello")]).as_h.has_key?("output_config").should be_false
    end

    it "does not mutate the original schema" do
      schema = j(%({"name": "response", "strict": true,
        "schema": {"type": "object", "strict": true, "properties": {"name": {"type": "string"}}}})).as_h

      AnthropicSpec.render([user("Hello")], schema: schema)

      schema["schema"].as_h.has_key?("strict").should be_true
    end

    it "sends the end user as metadata, and a compaction as a context edit" do
      payload = protocol.apply_end_user(AnthropicSpec::Payload.new, "user-42")
      payload = protocol.apply_compaction(payload,
        j(%({"at": 150000, "instructions": "Keep the code", "pause_after": true})).as_h)

      JSON::Any.new(payload).should eq(j(%({"metadata": {"user_id": "user-42"},
        "context_management": {"edits": [{"type": "compact_20260112",
          "trigger": {"type": "input_tokens", "value": 150000}, "instructions": "Keep the code",
          "pause_after_compaction": true}]}})))
      protocol.compaction_edit(AnthropicSpec::Payload.new).should eq({"type" => JSON::Any.new("compact_20260112")})
      protocol.apply_compaction_headers({"anthropic-beta" => "mine"}, AnthropicSpec::Payload.new).should eq(
        {"anthropic-beta" => "mine,compact-2026-01-12"})
    end
  end

  describe "#render_payload with thinking" do
    it "sends a budget as enabled thinking" do
      payload = render_thinking("claude-sonnet-4-5", thinking(budget: 2048), reasoning_options: "[#{BUDGET}]")

      payload["thinking"].should eq(j(%({"type": "enabled", "budget_tokens": 2048})))
      payload.as_h.has_key?("output_config").should be_false
    end

    it "turns on adaptive thinking beside effort on generations without a budget" do
      payload = render_thinking("claude-opus-4-7", thinking(effort: :xhigh), reasoning_options: "[#{EFFORTS}]")

      payload["thinking"].should eq(j(%({"type": "adaptive"})))
      payload["output_config"].should eq(j(%({"effort": "xhigh"})))
    end

    it "sizes a budget from the effort on generations that take one" do
      payload = render_thinking("claude-opus-4-5", thinking(effort: :medium),
        reasoning_options: %([{"type": "effort", "values": ["low", "medium", "high"]}, #{BUDGET}]))

      payload["thinking"].should eq(j(%({"type": "enabled", "budget_tokens": 4095})))
      payload["output_config"].should eq(j(%({"effort": "medium"})))
    end

    it "keeps the effort budget under max_tokens and above the minimum" do
      low = render_thinking("claude-sonnet-4-5", thinking(effort: :low), reasoning_options: "[#{BUDGET}]")

      low["thinking"].should eq(j(%({"type": "enabled", "budget_tokens": 1024})))
      low["output_config"].should eq(j(%({"effort": "low"})))
    end

    it "raises the effort budget to the minimum the model takes" do
      payload = render_thinking("claude-sonnet-4-5", thinking(effort: :low),
        reasoning_options: %([{"type": "budget_tokens", "min": 2048}]))

      payload["thinking"].should eq(j(%({"type": "enabled", "budget_tokens": 2048})))
    end

    it "sizes an effort the budget table does not list as high" do
      payload = render_thinking("claude-opus-4-5", thinking(effort: :max), reasoning_options: "[#{BUDGET}]",
        max_output_tokens: 100_000_i64)

      payload["thinking"].should eq(j(%({"type": "enabled", "budget_tokens": 63999})))
    end

    it "keeps the effort budget under the max_output_tokens of the request" do
      payload = render_thinking("claude-opus-4-5", thinking(effort: :medium),
        reasoning_options: %([{"type": "effort", "values": ["low", "medium", "high"]}, #{BUDGET}]),
        max_output_tokens: 4000_i64)

      payload["max_tokens"].should eq(4000)
      payload["thinking"].should eq(j(%({"type": "enabled", "budget_tokens": 3999})))
    end

    it "turns a bare switch into the smallest budget on generations that only take one" do
      payload = render_thinking("claude-haiku-4-5", thinking(enabled: true), reasoning_options: "[#{BUDGET}]")

      payload["thinking"].should eq(j(%({"type": "enabled", "budget_tokens": 1024})))
    end

    it "resolves a bare with_thinking to a request Claude honors" do
      model = AnthropicSpec.model("claude-opus-4-8", reasoning_options: "[#{EFFORTS}]")
      config = CrystalLLM::Thinking::Config.default.resolve(model)

      payload = render_thinking("claude-opus-4-8", config, reasoning_options: "[#{EFFORTS}]")

      payload["thinking"].should eq(j(%({"type": "adaptive"})))
      payload["output_config"].should eq(j(%({"effort": "medium"})))
    end

    it "sends a budget the registry does not advertise" do
      payload = render_thinking("claude-opus-4-7", thinking(budget: 2048), reasoning_options: "[#{EFFORTS}]")

      payload["thinking"].should eq(j(%({"type": "enabled", "budget_tokens": 2048})))
    end

    it "sends effort and budget side by side" do
      payload = render_thinking("claude-opus-4-5", thinking(effort: :high, budget: 4096),
        reasoning_options: %([{"type": "effort", "values": ["low", "medium", "high"]}, #{BUDGET}]))

      payload["thinking"].should eq(j(%({"type": "enabled", "budget_tokens": 4096})))
      payload["output_config"].should eq(j(%({"effort": "high"})))
    end

    it "asks for adaptive thinking when a display is set without a budget" do
      payload = render_thinking("claude-opus-4-7", thinking(effort: :high, display: :summarized),
        reasoning_options: "[#{EFFORTS}]")

      payload["thinking"].should eq(j(%({"type": "adaptive", "display": "summarized"})))
      payload["output_config"].should eq(j(%({"effort": "high"})))
    end

    it "carries a display on enabled thinking when a budget is set" do
      payload = render_thinking("claude-sonnet-4-6", thinking(budget: 4096, display: :summarized),
        reasoning_options: "[#{EFFORTS}, #{BUDGET}]")

      payload["thinking"].should eq(j(%({"type": "enabled", "budget_tokens": 4096, "display": "summarized"})))
    end

    it "merges thinking effort with schema output_config" do
      schema = %({"name": "response", "schema": {"type": "object", "properties": {"name": {"type": "string"}}}})

      payload = render_thinking("claude-opus-4-7", thinking(effort: :high), schema: schema,
        reasoning_options: "[#{EFFORTS}]")

      payload["output_config"].should eq(j(%({"effort": "high", "format": {"type": "json_schema",
        "schema": {"type": "object", "properties": {"name": {"type": "string"}}}}})))
    end

    it "omits thinking when effort is none" do
      payload = render_thinking("claude-opus-4-7", thinking(effort: :none), reasoning_options: "[#{EFFORTS}]")

      payload.as_h.has_key?("thinking").should be_false
      payload.as_h.has_key?("output_config").should be_false
    end

    it "sends disabled thinking when the model accepts it" do
      payload = render_thinking("claude-sonnet-5", thinking(enabled: false),
        reasoning_options: %([{"type": "toggle"}, #{EFFORTS}]))

      payload["thinking"].should eq(j(%({"type": "disabled"})))
    end

    it "sends between_tools when turning thinking off on Sonnet 5.5" do
      payload = render_off("claude-sonnet-5-5")

      payload["thinking"].should eq(j(%({"type": "between_tools"})))
      payload.as_h.has_key?("output_config").should be_false
    end

    it "does not treat accidental claude-sonnet-5-5 suffixes as Sonnet 5.5" do
      render_off("evilclaude-sonnet-5-5")["thinking"]["type"].should eq("disabled")
    end

    it "resolves with_thinking(false) to between_tools on Sonnet 5.5" do
      CrystalLLM::Provider.register :anthropic, CrystalLLM::Providers::Anthropic
      model = AnthropicSpec.model("claude-sonnet-5-5", reasoning_options: "[#{EFFORTS}]")
      config = CrystalLLM::Thinking::Config.disabled.resolve(model).not_nil!

      payload = render_off("claude-sonnet-5-5", config)

      config.enabled.should be_false
      payload["thinking"].should eq(j(%({"type": "between_tools"})))
    end
  end

  describe "#build_thinking_block" do
    it "is nil without thinking" do
      protocol.build_thinking_block(answer(nil)).should be_nil
    end

    it "sends thinking text with its signature" do
      message = answer(CrystalLLM::Thinking.new(text: "why", signature: "sig"))

      protocol.build_thinking_block(message).should eq(
        j(%({"type": "thinking", "thinking": "why", "signature": "sig"})).as_h)
    end

    it "sends a signature-only block as redacted thinking" do
      protocol.build_thinking_block(answer(CrystalLLM::Thinking.new(signature: "sig"))).should eq(
        j(%({"type": "redacted_thinking", "data": "sig"})).as_h)
    end

    it "sends no block without a signature Claude issued" do
      unsigned = answer(CrystalLLM::Thinking.new(text: "why"))
      unknown = answer(CrystalLLM::Thinking.new(text: "why", signature: "gemini-signature"), producer: nil)

      protocol.build_thinking_block(unsigned).should be_nil
      protocol.build_thinking_block(unknown).should be_nil
    end
  end

  describe "#prepend_thinking_blocks" do
    it "puts the stored thinking block first" do
      message = answer(CrystalLLM::Thinking.new(text: "why", signature: "sig"))

      result = protocol.prepend_thinking_blocks(blocks(%([{"type": "text", "text": "hi"}])), message)

      result.map(&.["type"].as_s).should eq(%w[thinking text])
    end

    it "leaves the blocks alone when the message has no thinking" do
      given = blocks(%([{"type": "text", "text": "hi"}]))

      protocol.prepend_thinking_blocks(given.dup, AnthropicSpec.assistant("hi")).should eq(given)
    end
  end

  describe "thinking replay" do
    it "replays a stored thinking block even when the request asks for no thinking" do
      message = answer(CrystalLLM::Thinking.new(text: "why", signature: "sig"),
        tool_calls: {"toolu_1" => AnthropicSpec.tool_call("toolu_1", "weather")})

      block_types(protocol.render_message(message, thinking: nil)).should eq(%w[thinking text tool_use])
    end

    it "keeps a display-omitted thinking block as thinking, not redacted data" do
      given = blocks(%([{"type": "thinking", "thinking": "", "signature": "sig"}, {"type": "text", "text": "hi"}]))
      thinking = CrystalLLM::Thinking.build(text: protocol.parse_thinking_content(given),
        signature: protocol.parse_thinking_signature(given))

      protocol.build_thinking_block(answer(thinking)).should eq(
        j(%({"type": "thinking", "thinking": "", "signature": "sig"})).as_h)
    end
  end

  describe "#portable_raw_content" do
    search = %({"type": "server_tool_use", "id": "srv_1", "name": "tool_search_tool_bm25"})
    text = %({"type": "text", "text": "hi"})
    portable = ->(raw_content : String?) do
      AnthropicSpec.protocol.portable(AnthropicSpec.assistant("hi", raw_content: raw_content.try { |raw| j(raw) }))
    end

    it "keeps a tool search turn without its thinking for another model" do
      portable.call(%([{"type": "thinking", "thinking": "Hmm"}, #{search}, #{text}])).should eq(
        j("[#{search}, #{text}]"))
    end

    it "keeps nothing from a turn without a tool search" do
      portable.call("[#{text}]").should be_nil
      portable.call(nil).should be_nil
    end

    it "keeps nothing from a tool search turn that used another server tool" do
      portable.call(%([#{search}, {"type": "web_search_tool_result", "tool_use_id": "srv_2"}])).should be_nil
    end
  end

  describe "#inject_cache_control" do
    it "leaves a block that already carries cache_control alone" do
      given = blocks(%([{"type": "text", "text": "hi", "cache_control": {"type": "ephemeral", "ttl": "1h"}}]))

      protocol.inject_cache_control(given.dup).should eq(given)
    end

    it "leaves a trailing block it cannot annotate alone" do
      protocol.inject_cache_control([JSON::Any.new("plain")]).should eq([JSON::Any.new("plain")])
      protocol.inject_cache_control([] of JSON::Any).should be_empty
    end

    it "annotates the trailing block" do
      given = blocks(%([{"type": "text", "text": "hi"}]))

      protocol.inject_cache_control(given).last["cache_control"].should eq(j(%({"type": "ephemeral"})))
    end
  end

  describe "#parse_thinking_signature" do
    it "reads the data field off a redacted thinking block" do
      protocol.parse_thinking_signature(blocks(%([{"type": "redacted_thinking", "data": "blob"}]))).should eq("blob")
    end

    it "is nil when no block carries thinking" do
      protocol.parse_thinking_signature(blocks(%([{"type": "text"}]))).should be_nil
      protocol.parse_thinking_content(blocks(%([{"type": "text"}]))).should be_nil
    end

    it "falls back to the text field of a thinking block" do
      protocol.parse_thinking_content(blocks(%([{"type": "thinking", "text": "why"}]))).should eq("why")
    end
  end

  describe "#build_thinking_payload" do
    model = AnthropicSpec.model("claude-3-haiku")
    build = ->(config : CrystalLLM::Thinking::Config?) do
      AnthropicSpec.protocol.build_thinking_payload(config, model, 4096_i64).try { |payload| JSON::Any.new(payload) }
    end

    it "is nil when thinking is off or explicitly none" do
      build.call(nil).should be_nil
      build.call(thinking(effort: :none)).should be_nil
    end

    it "asks for no thinking mode without an effort, budget, or display" do
      adaptive = AnthropicSpec.model("claude-opus-4-7",
        reasoning_options: %([{"type": "effort", "values": ["low", "high"]}]))

      protocol.build_thinking_payload(CrystalLLM::Thinking::Config.default, adaptive, 4096_i64).should eq(
        AnthropicSpec::Payload.new)
    end

    it "sends effort alone when the registry lists no thinking controls" do
      build.call(thinking(effort: :high)).should eq(j(%({"output_config": {"effort": "high"}})))
    end

    it "keeps a budget out of output_config" do
      build.call(thinking(budget: 1024)).should eq(j(%({"thinking": {"type": "enabled", "budget_tokens": 1024}})))
    end

    it "asks for adaptive thinking to carry a display without a budget" do
      build.call(thinking(display: :summarized)).should eq(
        j(%({"thinking": {"type": "adaptive", "display": "summarized"}})))
    end

    it "sends disabled for models that still accept it" do
      build.call(thinking(enabled: false)).should eq(j(%({"thinking": {"type": "disabled"}})))
    end

    it "sends between_tools for Claude Sonnet 5.5" do
      sonnet = AnthropicSpec.model("claude-sonnet-5-5")

      protocol.build_thinking_payload(thinking(enabled: false), sonnet, 4096_i64).should eq(
        j(%({"thinking": {"type": "between_tools"}})).as_h)
    end

    it "does not ask a provider that has no such model" do
      FakeLLM.register
      plain = AnthropicSpec::Protocol.new(FakeLLM::Provider.new(FakeLLM.config), AnthropicSpec.model)

      plain.thinking_off_type(AnthropicSpec.model("claude-sonnet-5-5")).should eq("disabled")
    end
  end

  describe "#warn_unsupported_citations" do
    it "warns when citations are asked of a model without them" do
      log = capture_log { AnthropicSpec.render([user("Hi")], citations: true) }

      log.should match(/claude-sonnet-4-5 does not support citations/)
    end

    it "stays quiet for a model that has them" do
      model = AnthropicSpec.model(capabilities: %w[citations])

      capture_log { AnthropicSpec.render([user("Hi")], model: model, citations: true) }.should_not contain("citations")
    end
  end

  describe "#render_count_tokens_payload" do
    it "keeps the messages request shape without max_tokens or stream" do
      model = AnthropicSpec.model("claude-haiku-4-5")
      messages = [AnthropicSpec.system("Be terse."), user("Hello")]

      payload = protocol.render_count_tokens_payload(messages, tools: AnthropicSpec.tools, model: model)

      JSON::Any.new(payload).should eq(j(%({"model": "claude-haiku-4-5",
        "messages": [{"role": "user", "content": [{"type": "text", "text": "Hello"}]}],
        "system": [{"type": "text", "text": "Be terse."}]})))
    end
  end

  describe "#parse_count_tokens_response" do
    it "reads input_tokens" do
      response = CrystalLLM::Transport::Response.new(status: 200, body: j(%({"input_tokens": 42})))

      protocol.parse_count_tokens_response(response).should eq(42)
    end
  end

  describe "provider-managed file support" do
    it "accepts images, PDFs and text files" do
      pdf = CrystalLLM::Attachment.new(IO::Memory.new("x"), filename: "a.pdf")
      docx = CrystalLLM::Attachment.new(IO::Memory.new("x"), filename: "a.docx")

      protocol.attachable?(pdf).should be_true
      protocol.attachable?(docx).should be_false
      protocol.file_references?.should be_true
      protocol.upload_threshold.should eq(24 * 1024 * 1024)
    end
  end
end
