# ported from spec/ruby_llm/protocols/responses/chat_spec.rb @ ruby_llm 2.3.0
require "../responses_helper"

private def j(text : String) : JSON::Any
  ResponsesSpec.json(text)
end

private def user(content : String) : CrystalLLM::Message
  ResponsesSpec.user(content)
end

private def render_payload(messages, **options) : JSON::Any
  ResponsesSpec.render_payload(messages, **options)
end

private def parse(output : String, *, usage : String = "{}") : CrystalLLM::Message
  ResponsesSpec.parse_output(output, usage: usage)
end

private def parse_body(body : String) : CrystalLLM::Message
  ResponsesSpec.parse(j(body))
end

private def image(**options) : CrystalLLM::Attachment
  CrystalLLM::Attachment.new(Path[ResponsesSpec::FIXTURES, "ruby.png"], **options)
end

private def openai_usage : CrystalLLM::Accounting::Usage::Entry
  CrystalLLM::Accounting::Usage::Entry.new(operation: "chat", provider: "openai", model: "gpt-5.6-luna",
    status: "succeeded")
end

private def weather_call : Hash(String, CrystalLLM::ToolCall)
  {"call_1" => CrystalLLM::ToolCall.new(id: "call_1", name: "weather", arguments: {} of String => JSON::Any)}
end

private PHASED_OUTPUT = %([
  {"type": "reasoning", "id": "rs_1", "encrypted_content": "only", "summary": []},
  {"type": "message", "id": "msg_1", "role": "assistant", "status": "completed", "phase": "final_answer",
   "content": [{"type": "output_text", "text": "Done."}]}
])

# PHASED_OUTPUT with its last item changed by *fields*, and *extra* items
# inserted before it.
private def phased(fields : String = "{}", *, insert : String? = nil, append : String? = nil) : String
  items = j(PHASED_OUTPUT).as_a
  last = items.last.as_h.merge(j(fields).as_h)
  items[-1] = JSON::Any.new(last)
  items.insert(1, JSON::Any.new(last.merge(j(insert).as_h))) if insert
  items << JSON::Any.new(last.merge(j(append).as_h)) if append
  items.to_json
end

describe CrystalLLM::Protocols::Responses::Chat do
  describe "#parse_completion_body" do
    it "raises an error the body reports as a String" do
      expect_raises(CrystalLLM::ServerError, "overloaded") { parse_body(%({"error": "overloaded"})) }
    end

    it "raises the same class the stream raises for a failed response" do
      body = j(%({"status": "failed", "error": {"code": "rate_limit_exceeded", "message": "Slow down"}}))

      expect_raises(CrystalLLM::RateLimitError, /Slow down/) do
        ResponsesSpec.protocol.parse_completion_body(body, raw: body.as_h)
      end
    end

    it "raises for a failed response with no error object" do
      body = j(%({"status": "failed", "error": null, "output": []}))

      expect_raises(CrystalLLM::Error, "The provider reported a failed response") do
        ResponsesSpec.protocol.parse_completion_body(body, raw: body.as_h)
      end
    end
  end

  describe "#render_payload" do
    it "preserves original detail for OpenAI tool-returned images, and high detail elsewhere" do
      message = CrystalLLM::Message.new(role: "tool", content: "Page image", tool_call_id: "call_1",
        attachments: [image(resolution: "original")])

      openai = render_payload([message])
      other = render_payload([message], protocol: ResponsesSpec.plain_protocol)

      openai["input"][1]["content"][1]["detail"].should eq("original")
      other["input"][1]["content"][1]["detail"].should eq("high")
      openai["input"][0].should eq(j(%({"type": "function_call_output", "call_id": "call_1",
                                        "output": "Page image"})))
      openai["input"][1]["role"].should eq("user")
      openai["input"][1]["content"][0].should eq(j(%({"type": "input_text",
                                                     "text": "Attachments from tool call call_1:"})))
    end

    it "runs stateless and replays encrypted reasoning" do
      payload = render_payload([user("hi")], protocol: ResponsesSpec.plain_protocol)

      payload["store"].should eq(false)
      payload["include"].should eq(j(%(["reasoning.encrypted_content"])))
      payload.as_h.keys.should eq(%w[model input stream store include])
    end

    it "asks for encrypted reasoning whatever the model is named" do
      %w[gpt-4.1-mini grok-4-fast-reasoning deepseek-reasoner prod-reasoner].each do |id|
        payload = render_payload([user("hi")], model: ResponsesSpec.model(id), protocol: ResponsesSpec.plain_protocol)

        payload["model"].should eq(id)
        payload["include"].should eq(j(%(["reasoning.encrypted_content"])))
      end
    end

    it "sends the temperature and the output limit when they are given" do
      payload = ResponsesSpec.protocol.render_payload([user("hi")], tools: ResponsesSpec.tools, temperature: 0.2,
        model: ResponsesSpec.model, max_output_tokens: 64_i64, stream: true)

      payload["temperature"].should eq(0.2)
      payload["max_output_tokens"].should eq(64)
      payload["stream"].should eq(true)
    end

    it "turns system messages into instructions" do
      messages = [
        CrystalLLM::Message.new(role: "system", content: "Be brief."),
        CrystalLLM::Message.new(role: "system", content: "Be kind."),
        user("hi"),
      ]

      payload = render_payload(messages)

      payload["instructions"].should eq("Be brief.\n\nBe kind.")
      payload["input"].should eq(j(%([{"role": "user", "content": "hi"}])))
    end

    it "replays reasoning, tool calls, and tool outputs as items" do
      messages = [
        user("weather?"),
        CrystalLLM::Message.new(
          role: "assistant",
          content: "",
          thinking: CrystalLLM::Thinking.new(signature: "ENCRYPTED"),
          tool_calls: weather_call,
          usage_entries: [openai_usage]
        ),
        CrystalLLM::Message.new(role: "tool", content: "Sunny", tool_call_id: "call_1"),
      ]

      payload = render_payload(messages)

      payload["input"][1].should eq(j(%({"type": "reasoning", "summary": [], "encrypted_content": "ENCRYPTED"})))
      payload["input"][2].should eq(j(%({"type": "function_call", "call_id": "call_1", "name": "weather",
                                         "arguments": "{}"})))
      payload["input"][3].should eq(j(%({"type": "function_call_output", "call_id": "call_1", "output": "Sunny"})))
    end

    it "replays the summary of its own reasoning beside the signature" do
      message = CrystalLLM::Message.new(role: "assistant", content: "Done",
        thinking: CrystalLLM::Thinking.new(text: "Plan", signature: "ENCRYPTED"), usage_entries: [openai_usage])

      render_payload([message])["input"][0].should eq(j(%({"type": "reasoning",
        "summary": [{"type": "summary_text", "text": "Plan"}], "encrypted_content": "ENCRYPTED"})))
    end

    it "leaves out a signature whose producer is unknown or another provider" do
      unknown = CrystalLLM::Message.new(role: "assistant", content: "Done",
        thinking: CrystalLLM::Thinking.new(signature: "ENCRYPTED"))
      foreign = CrystalLLM::Message.new(role: "assistant", content: "Done",
        thinking: CrystalLLM::Thinking.new(signature: "ENCRYPTED"),
        usage_entries: [CrystalLLM::Accounting::Usage::Entry.new(operation: "chat", provider: "anthropic",
          model: "claude", status: "succeeded")])

      render_payload([unknown, foreign])["input"].as_a.map { |item| item["role"]? }.should eq(%w[assistant assistant])
    end

    it "replays assistant text as output_text content" do
      messages = [
        user("hi"),
        CrystalLLM::Message.new(role: "assistant", content: "Hello!", finish_reason: "MAX_TOKENS"),
      ]

      payload = render_payload(messages)

      payload["input"][1].should eq(j(%({"role": "assistant", "content": [{"type": "output_text",
                                         "text": "Hello!"}]})))
    end

    it "sends assistant attachments in a user item after the assistant text" do
      messages = [
        user("Draw a boat"),
        CrystalLLM::Message.new(role: "assistant", content: "Here it is", attachments: [image]),
      ]

      payload = render_payload(messages)

      payload["input"][1].should eq(j(%({"role": "assistant", "content": [{"type": "output_text",
                                         "text": "Here it is"}]})))
      payload["input"][2]["role"].should eq("user")
      payload["input"][2]["content"].as_a.map(&.["type"]).should eq(%w[input_text input_image])
      payload["input"][2]["content"][0]["text"].should eq("Attachments from the assistant:")
    end

    it "keeps an assistant turn that only carries attachments" do
      messages = [
        user("Draw a boat"),
        CrystalLLM::Message.new(role: "assistant", content: nil, attachments: [image]),
      ]

      payload = render_payload(messages)

      payload["input"].as_a.size.should eq(2)
      payload["input"][1]["content"].as_a.map(&.["type"]).should eq(%w[input_text input_image])
    end

    it "sends assistant attachments after the function calls of the same turn" do
      message = CrystalLLM::Message.new(role: "assistant", content: "", attachments: [image],
        tool_calls: weather_call)

      payload = render_payload([message])

      payload["input"].as_a.map { |item| item["type"]? || item["role"] }.should eq(%w[function_call user])
    end

    it "sends a user message's attachments as parts beside its text" do
      message = CrystalLLM::Message.new(role: "user", content: "Describe", attachments: [image])

      content = render_payload([message])["input"][0]["content"]

      content.as_a.map(&.["type"]).should eq(%w[input_text input_image])
      content[1]["image_url"].as_s.should start_with("data:image/png;base64,")
    end

    it "sends the phase stored on an assistant message with its edited text" do
      message = CrystalLLM::Message.new(role: "assistant", content: "Edited answer", phase: "commentary")

      render_payload([message])["input"].should eq(j(%([{"role": "assistant",
        "content": [{"type": "output_text", "text": "Edited answer"}], "phase": "commentary"}])))
    end

    it "keeps the namespace of a replayed function call, and leaves it out otherwise" do
      call = CrystalLLM::ToolCall.new(id: "call_1", name: "lookup", namespace: "crm",
        arguments: j(%({"id": 7})).as_h)
      message = CrystalLLM::Message.new(role: "assistant", content: "", tool_calls: {"call_1" => call})

      render_payload([message])["input"][0].should eq(j(%({"type": "function_call", "call_id": "call_1",
        "name": "lookup", "namespace": "crm", "arguments": "{\\"id\\":7}"})))
    end

    it "sends empty arguments for a replayed raw call whose arguments were malformed" do
      raw = j(%([{"type": "function_call", "call_id": "call_1", "name": "weather", "arguments": "{\\"city\\":"},
                 {"type": "web_search_call", "id": "ws_1"}]))
      call = CrystalLLM::ToolCall.new(id: "c1", provider_call_id: "call_1", name: "weather",
        malformed_arguments: %({"city":))
      message = CrystalLLM::Message.new(role: "assistant", content: "", raw_content: raw,
        tool_calls: {"c1" => call})

      input = render_payload([message])["input"]

      input[0]["arguments"].should eq("{}")
      input[1].should eq(raw[1])
    end

    it "renders structured output as a text format" do
      schema = j(%({"name": "response", "schema": {"type": "object"}, "strict": true})).as_h

      payload = render_payload([user("hi")], schema: schema)

      payload["text"].should eq(j(%({"format": {"type": "json_schema", "name": "response",
                                     "schema": {"type": "object"}, "strict": true}})))
    end

    it "sends a schema with optional properties non-strict unless it says otherwise" do
      schema = j(%({"name": "response", "schema": {"type": "object", "properties": {"a": {"type": "string"}},
                    "required": []}})).as_h

      render_payload([user("hi")], schema: schema)["text"]["format"]["strict"].should eq(false)
    end

    it "maps thinking effort to reasoning" do
      thinking = CrystalLLM::Thinking::Config.new(effort: "low")

      payload = render_payload([user("hi")], thinking: thinking)

      payload["reasoning"].should eq(j(%({"effort": "low"})))
    end

    it "asks for a reasoning summary when display is summarized" do
      thinking = CrystalLLM::Thinking::Config.new(effort: "low", display: :summarized)

      payload = render_payload([user("hi")], thinking: thinking)

      payload["reasoning"].should eq(j(%({"effort": "low", "summary": "auto"})))
    end

    it "sends no reasoning when there is none to ask for" do
      render_payload([user("hi")]).as_h.has_key?("reasoning").should be_false
    end

    it "renders prompt cache params for any Responses-compatible provider" do
      caching = j(%({"key": "repo:crystal_llm", "ttl": "30m"})).as_h

      [ResponsesSpec.protocol, ResponsesSpec.plain_protocol].each do |protocol|
        payload = render_payload([user("hi")], protocol: protocol, caching: caching)

        payload["prompt_cache_key"].should eq("repo:crystal_llm")
        payload["prompt_cache_options"].should eq(j(%({"ttl": "30m"})))
      end
    end

    it "renders a cache mode and a lifetime given in seconds" do
      payload = render_payload([user("hi")], caching: j(%({"mode": "explicit", "ttl": 3600})).as_h)

      payload["prompt_cache_options"].should eq(j(%({"mode": "explicit", "ttl": "1h"})))
      payload.as_h.has_key?("prompt_cache_key").should be_false
    end

    it "translates deprecated retention into a prompt cache ttl" do
      payload = nil
      log = capture_log { payload = render_payload([user("hi")], caching: j(%({"retention": "24h"})).as_h) }

      payload.not_nil!["prompt_cache_options"].should eq(j(%({"ttl": "24h"})))
      log.should match(/retention: is deprecated/)
    end

    it "rejects the cache options it has no parameter for" do
      expect_raises(ArgumentError, "Responses prompt caching accepts :key, :ttl, and :mode, got :scope, :pin") do
        render_payload([user("hi")], caching: j(%({"scope": "team", "ttl": "5m", "pin": true})).as_h)
      end
      ResponsesSpec.protocol.cache_names.should eq(%w[key ttl mode retention])
    end

    it "sends no cache params when caching is on without options, or off" do
      [true, false, nil].each do |caching|
        payload = render_payload([user("hi")], caching: caching)

        payload.as_h.keys.should eq(%w[model input stream store])
      end
    end

    it "marks cache boundaries without disabling implicit caching" do
      messages = [user("Long context").cache_until_here, user("hi")]

      payload = render_payload(messages)

      payload["input"][0]["content"].should eq(j(%([{"type": "input_text", "text": "Long context",
                                                    "prompt_cache_breakpoint": {"mode": "explicit"}}])))
      payload["input"].as_a.last.should eq(j(%({"role": "user", "content": "hi"})))
      payload.as_h.has_key?("prompt_cache_options").should be_false
    end

    it "marks the last part of a cache-bounded message that carries attachments" do
      message = CrystalLLM::Message.new(role: "user", content: "Long context", attachments: [image]).cache_until_here

      content = render_payload([message])["input"][0]["content"]

      content[0].as_h.has_key?("prompt_cache_breakpoint").should be_false
      content[1]["type"].should eq("input_image")
      content[1]["prompt_cache_breakpoint"].should eq(j(%({"mode": "explicit"})))
    end

    it "leaves cache boundaries out when caching is turned off" do
      messages = [
        CrystalLLM::Message.new(role: "system", content: "Stable instructions").cache_until_here,
        user("Long context").cache_until_here,
      ]

      payload = render_payload(messages, caching: false)

      payload["instructions"].should eq("Stable instructions")
      payload["input"].should eq(j(%([{"role": "user", "content": "Long context"}])))
    end

    it "preserves cache options alongside explicit boundaries" do
      message = user("Long context").cache_until_here

      payload = render_payload([message], caching: j(%({"ttl": "30m"})).as_h)

      payload["prompt_cache_options"].should eq(j(%({"ttl": "30m"})))
      payload["input"][0]["content"][-1]["prompt_cache_breakpoint"].should eq(j(%({"mode": "explicit"})))
    end

    it "sends cache-bounded system messages as input items" do
      messages = [
        CrystalLLM::Message.new(role: "system", content: "Stable instructions").cache_until_here,
        user("hi"),
      ]

      payload = render_payload(messages)

      payload.as_h.has_key?("instructions").should be_false
      payload["input"][0].should eq(j(%({"role": "system", "content": [{"type": "input_text",
        "text": "Stable instructions", "prompt_cache_breakpoint": {"mode": "explicit"}}]})))
    end

    it "sends system messages that carry files as input items" do
      messages = [
        CrystalLLM::Message.new(role: "system", content: "Follow the style guide", attachments: [image]),
        user("hi"),
      ]

      payload = render_payload(messages)

      payload.as_h.has_key?("instructions").should be_false
      payload["input"][0]["role"].should eq("system")
      payload["input"][0]["content"].as_a.map(&.["type"]).should eq(%w[input_text input_image])
    end

    it "keeps unmarked system messages after the cache-bounded one they follow" do
      messages = [
        CrystalLLM::Message.new(role: "system", content: "Shared policy").cache_until_here,
        CrystalLLM::Message.new(role: "system", content: "Today is Monday."),
        user("hi"),
      ]

      payload = render_payload(messages)

      payload.as_h.has_key?("instructions").should be_false
      payload["input"].as_a.map(&.["role"]).should eq(%w[system system user])
      payload["input"][0]["content"][0]["text"].should eq("Shared policy")
      payload["input"][1]["content"].should eq("Today is Monday.")
    end

    it "sends system messages ahead of the conversation they follow" do
      messages = [
        user("hi"),
        CrystalLLM::Message.new(role: "assistant", content: "Hello!"),
        user("again"),
        CrystalLLM::Message.new(role: "system", content: "Shared policy").cache_until_here,
      ]

      payload = render_payload(messages)

      payload["input"].as_a.map(&.["role"]).should eq(%w[system user assistant user])
    end

    it "keeps cache-bounded system messages ahead of a compaction" do
      compaction = CrystalLLM::Message.new(role: "assistant", content: nil,
        raw_content: j(%({"object": "response.compaction", "output": [{"type": "compaction", "id": "cmp_1"}]})))
      messages = [
        CrystalLLM::Message.new(role: "system", content: "Shared policy").cache_until_here,
        user("old question"),
        compaction,
        user("new question"),
      ]

      payload = render_payload(messages)

      payload["input"].as_a.map { |item| item["role"]? || item["type"] }.should eq(%w[system compaction user])
    end

    it "warns when the model is not known to cite" do
      log = capture_log { render_payload([user("hi")], citations: true) }

      log.should match(/gpt-5.6-luna does not support citations/)
    end
  end

  describe "tool namespaces" do
    it "carries namespaces natively" do
      ResponsesSpec.protocol.native_tool_namespace?("crm").should be_true
    end
  end

  describe "#wire_parameters" do
    it "names the settings its parameters carry" do
      parameters = ResponsesSpec.protocol.wire_parameters

      parameters["reasoning"].should eq("thinking")
      parameters["reasoning.effort"].should eq("thinking")
      parameters["max_output_tokens"].should eq("max_output_tokens")
      parameters["temperature"].should eq("temperature")
    end

    it "reads the wire name of a parameter the model does not take, which Protocol maps to its setting" do
      body = %({"error": {"message": "Unsupported parameter: 'reasoning.effort'", "param": "reasoning.effort",
                          "code": "unsupported_parameter"}})

      ResponsesSpec.protocol.parse_unsupported_parameter(http_response(400, body)).should eq("reasoning.effort")
    end
  end

  describe "#apply_compaction" do
    it "asks OpenAI to compact the context past a threshold" do
      payload = ResponsesSpec.protocol.apply_compaction(j(%({"model": "m"})).as_h, j(%({"at": 50000})).as_h)

      payload.should eq(j(%({"model": "m", "context_management": [{"type": "compaction",
                             "compact_threshold": 50000}]})).as_h)
    end

    it "compacts on OpenAI's side only when the threshold is the one option" do
      protocol = ResponsesSpec.protocol

      protocol.server_compaction?(j(%({"at": 50000})).as_h).should be_true
      protocol.server_compaction?(CrystalLLM::Protocol::Payload.new).should be_true
      protocol.server_compaction?(j(%({"instructions": "Keep names"})).as_h).should be_false
      ResponsesSpec.plain_protocol.server_compaction?(j(%({"at": 50000})).as_h).should be_false
    end

    it "drops the request on a service that does not serve the parameter" do
      payload = j(%({"model": "m"})).as_h
      log = capture_log do
        ResponsesSpec.plain_protocol.apply_compaction(payload, j(%({"at": 50000})).as_h).should eq(payload)
      end

      log.should match(/has no context compaction parameter/)
    end
  end

  describe "file uploads" do
    it "uploads PDFs and documents past the inline limit as user data, and nothing else" do
      protocol = ResponsesSpec.protocol
      pdf = CrystalLLM::Attachment.new(IO::Memory.new("%PDF-1.4"), filename: "report.pdf")
      document = CrystalLLM::Attachment.new(IO::Memory.new("PK"), filename: "report.docx",
        mime_type: "application/vnd.openxmlformats-officedocument.wordprocessingml.document")

      protocol.file_references?.should be_true
      protocol.upload_threshold.should eq(50.0 * 1024 * 1024)
      protocol.attachable?(pdf).should be_true
      protocol.attachable?(document).should be_true
      protocol.attachable?(image).should be_false
      protocol.large_upload?(pdf).should be_false
      protocol.upload_options(pdf).should eq(j(%({"purpose": "user_data"})).as_h)
    end
  end

  describe "#parse_completion_response" do
    it "joins output_text parts into content" do
      message = parse(%([{"type": "message", "content": [{"type": "output_text", "text": "Hello"},
                                                         {"type": "output_text", "text": " world"}]}]))

      message.content.should eq("Hello world")
      message.model.should eq("gpt-5.6-luna")
      message.role.should eq("assistant")
      message.raw.should be_a(CrystalLLM::Transport::Response)
    end

    it "preserves web, file-search and container-file citations" do
      citations = parse(%([{"type": "message", "content": [{
        "type": "output_text", "text": "Ruby facts", "annotations": [
          {"type": "url_citation", "url": "https://ruby-lang.org", "title": "Ruby", "start_index": 0,
           "end_index": 4},
          {"type": "file_citation", "file_id": "file_facts", "filename": "facts.pdf", "index": 0},
          {"type": "container_file_citation", "container_id": "container_1", "file_id": "file_report",
           "filename": "report.txt", "start_index": 5, "end_index": 10},
          {"type": "file_path", "file_id": "file_download", "index": 1}
        ]}]}])).citations

      citations.size.should eq(3)
      citations[0].url.should eq("https://ruby-lang.org")
      citations[0].title.should eq("Ruby")
      citations[0].text.should eq("Ruby")
      citations[0].source_id.should be_nil
      citations[1].source_id.should eq("file_facts")
      citations[1].title.should eq("facts.pdf")
      citations[1].source_index.should eq(0)
      citations[1].start_index.should be_nil
      citations[1].end_index.should be_nil
      citations[1].url.should be_nil
      citations[2].source_id.should eq("file_report")
      citations[2].title.should eq("report.txt")
      citations[2].text.should eq("facts")
    end

    it "places citation spans against all preceding response text" do
      message = parse(%([
        {"type": "message", "content": [{"type": "output_text", "text": "Café. "}]},
        {"type": "message", "content": [
          {"type": "output_text", "text": "Read "},
          {"type": "output_text", "text": "Ruby", "annotations": [
            {"type": "url_citation", "url": "https://ruby-lang.org", "start_index": 0, "end_index": 4}
          ]}
        ]}
      ]))
      citation = message.citations.first

      citation.start_index.should eq(13)
      citation.end_index.should eq(17)
      citation.text.should eq("Ruby")
      message.content.not_nil![citation.start_index.not_nil!...citation.end_index.not_nil!].should eq(citation.text)
    end

    it "reads the citations a service reports at the root of the response" do
      body = %({"model": "m", "status": "completed", "citations": ["https://example.com/a"],
                "output": [{"type": "message", "content": [{"type": "output_text", "text": "Hi"}]}]})

      citations = parse_body(body).citations

      citations.map(&.url).should eq(["https://example.com/a"])
      citations.first.source_index.should eq(0)
    end

    it "separates only the message items that carry text" do
      message = parse(%([{"type": "message", "content": []},
                         {"type": "message", "content": [{"type": "output_text", "text": "## Answer"}]}]))

      message.content.should eq("## Answer")
    end

    it "has no content when no item carries text" do
      parse(%([{"type": "reasoning", "summary": []}])).content.should be_nil
    end

    it "drops citation markers the model wrote without annotations" do
      marker = "\u{E200}cite\u{E202}turn0view0\u{E202}turn1view0\u{E201}"
      message = parse([{type: "message", content: [{type: "output_text", text: "No other changes. #{marker}",
                                                    annotations: [] of String}]}].to_json)

      message.content.should eq("No other changes.")
      message.citations.should be_empty
    end

    it "places citation spans against the text without citation markers" do
      marker = "\u{E200}cite\u{E202}turn0search0\u{E201}"
      message = parse([{type: "message", content: [{
        type: "output_text", text: "Matz #{marker}made Ruby", annotations: [
          {type: "url_citation", url: "https://ruby-lang.org", start_index: 5 + marker.size,
           end_index: 14 + marker.size},
        ],
      }]}].to_json)
      citation = message.citations.first

      message.content.should eq("Matz made Ruby")
      citation.start_index.should eq(5)
      citation.end_index.should eq(14)
      citation.text.should eq("made Ruby")
    end

    it "surfaces refusal parts as content" do
      message = parse(%([{"type": "message", "content": [{"type": "refusal",
                                                          "refusal": "I cannot help with that."}]}]))

      message.content.should eq("I cannot help with that.")
    end

    it "parses function calls keyed by call_id" do
      message = parse(%([{"type": "function_call", "call_id": "call_1", "name": "weather",
                          "arguments": "{\\"city\\":\\"Berlin\\"}"}]))

      message.tool_calls.keys.should eq(["call_1"])
      message.tool_calls["call_1"].not_nil!.name.should eq("weather")
      message.tool_calls["call_1"].not_nil!.arguments.should eq(j(%({"city": "Berlin"})).as_h)
      message.tool_calls["call_1"].not_nil!.id.should be_nil
      message.content.should eq("")
    end

    it "keeps the namespace of a function call" do
      message = parse(%([{"type": "function_call", "call_id": "call_1", "name": "lookup", "namespace": "crm",
                          "arguments": "{}"}]))

      message.tool_calls["call_1"].not_nil!.namespace.should eq("crm")
    end

    it "reads null function-call arguments as none and keeps other values that are not objects as malformed" do
      call = ->(arguments : String) do
        parse([{type: "function_call", call_id: "call_1", name: "now", arguments: arguments}].to_json)
          .tool_calls["call_1"].not_nil!
      end

      call.call("null").malformed_arguments?.should be_false
      call.call(%("x")).malformed_arguments.should eq(%("x"))
    end

    it "keeps function-call arguments that are not valid JSON on a call with empty arguments" do
      call = parse([{type: "function_call", call_id: "call_1", name: "weather",
                     arguments: %({"city":"Berlin")}].to_json).tool_calls["call_1"].not_nil!

      call.arguments.should be_empty
      call.malformed_arguments.should eq(%({"city":"Berlin"))
    end

    it "keeps approval request arguments that are not valid JSON on a remote call with empty arguments" do
      call = parse([{type: "mcp_approval_request", id: "mcpr_1", name: "deploy", server_label: "ops",
                     arguments: %({"env":)}].to_json).tool_calls["mcpr_1"].not_nil!

      call.remote?.should be_true
      call.malformed_arguments.should eq(%({"env":))
    end

    it "wraps malformed function-call arguments in a CrystalLLM error" do
      body = j({model: "gpt-5.6-luna", status: "incomplete", incomplete_details: {reason: "max_output_tokens"},
                output: [{type: "function_call", call_id: "call_1", name: "weather",
                          arguments: %({"city":"Berlin")}]}.to_json)
      response = CrystalLLM::Transport::Response.new(status: 200, body: body)

      error = expect_raises(CrystalLLM::ToolCallTruncatedError) do
        ResponsesSpec.protocol.parse_completion_body(body, raw: response)
      end

      error.should be_a(CrystalLLM::ToolCallParseError)
      error.should be_a(CrystalLLM::Error)
      error.response.should be(response)
      error.finish_reason.should eq("max_tokens")
      error.cause.should be_a(JSON::ParseException)
    end

    it "parses reasoning summaries and encrypted content into thinking" do
      message = parse(%([{"type": "reasoning", "summary": [{"type": "summary_text", "text": "Thinking..."}],
                          "encrypted_content": "ENCRYPTED"}]))

      message.thinking.not_nil!.text.should eq("Thinking...")
      message.thinking.not_nil!.signature.should eq("ENCRYPTED")
    end

    it "separates reasoning summary parts the way the stream does" do
      message = parse(%([{"type": "reasoning", "summary": [{"type": "summary_text", "text": "**First summary**"},
                                                           {"type": "summary_text", "text": "**Second summary**"}]}]))

      message.thinking.not_nil!.text.should eq("**First summary**\n\n**Second summary**")
    end

    it "maps usage with cached and reasoning tokens" do
      message = parse("[]", usage: %({"input_tokens": 10, "output_tokens": 7,
        "input_tokens_details": {"cached_tokens": 4}, "output_tokens_details": {"reasoning_tokens": 3}}))

      message.tokens.input.should eq(6)
      message.tokens.output.should eq(7)
      message.tokens.cache_read.should eq(4)
      message.tokens.thinking.should eq(3)
    end

    it "reads no usage from a response that reports none" do
      message = parse_body(%({"model": "m", "status": "completed", "output": []}))

      message.tokens.input.should be_nil
      message.tokens.output.should be_nil
    end

    it "counts the web searches the response reports in tool_usage" do
      message = parse_body(%({"model": "gpt-5.2", "status": "completed", "output": [],
        "usage": {"input_tokens": 8610, "output_tokens": 89},
        "tool_usage": {"image_gen": {"input_tokens": 0, "output_tokens": 0, "total_tokens": 0},
                       "web_search": {"num_requests": 2}}}))

      message.tokens.server_tool_use.should eq({"web_search_requests" => 2})
    end

    it "maps cache write tokens for models that bill cache writes" do
      message = parse("[]", usage: %({"input_tokens": 2048, "output_tokens": 7,
        "input_tokens_details": {"cached_tokens": 1920, "cache_write_tokens": 100}}))

      message.tokens.input.should eq(28)
      message.tokens.cache_read.should eq(1920)
      message.tokens.cache_write.should eq(100)
    end

    it "reads the content filter verdicts listed beside a response" do
      message = parse_body(%({"model": "m", "status": "completed", "output": [], "content_filters": [
        {"source_type": "prompt", "content_filter_results": {"hate": {"filtered": true, "severity": "high"}}}]}))

      message.content_filters.map(&.category).should eq(["hate"])
      message.content_filters.first.filtered?.should be_true
    end

    it "reports a tool-call stop as finish_reason for function calls" do
      message = parse(%([{"type": "function_call", "call_id": "call_1", "name": "weather", "arguments": "{}"}]))

      message.finish_reason.should eq("tool_calls")
      message.tool_call_stop?.should be_true
      message.stopped?.should be_false
    end

    it "reports a tool-call stop when the model calls a function after a program finished" do
      message = parse(%([{"type": "program_output", "call_id": "call_prog_123", "result": "{}", "status": "completed"},
        {"type": "function_call", "call_id": "call_1", "name": "weather", "arguments": "{}"}]))

      message.finish_reason.should eq("tool_calls")
    end

    it "stops for an approval a finished program left" do
      message = parse(%([{"type": "program_output", "call_id": "call_prog_123", "result": "{}", "status": "completed"},
        {"type": "mcp_approval_request", "id": "mcpr_1", "name": "roll", "server_label": "dice", "arguments": "{}"}]))

      message.finish_reason.should_not eq("pause_turn")
    end

    it "tells a call a program made from a call the model made" do
      program = %({"type": "program", "caller_id": "call_prog_123"})
      items = j(%([{"type": "function_call", "caller": #{program}},
        {"type": "function_call", "caller": {"type": "direct"}},
        {"type": "function_call"},
        {"type": "program_output", "caller": #{program}}])).as_a

      items.map { |item| ResponsesSpec.protocol.program_call?(item) }.should eq([true, false, false, false])
    end

    it "puts the sources a web search found in the server tool call result" do
      sources = %([{"type": "url", "url": "https://www.ruby-lang.org/en/downloads/", "title": "Downloads"},
                   {"type": "url"}])
      action = %({"type": "search", "query": "latest ruby", "sources": #{sources}})
      message = parse(%([{"type": "web_search_call", "id": "ws_1", "status": "completed", "action": #{action}},
                         {"type": "message", "content": [{"type": "output_text", "text": "Done"}]}]))
      call = message.server_tool_calls.first

      call.type.should eq("web_search_call")
      call.id.should eq("ws_1")
      call.input.should eq(j(action))
      call.result.should eq(j(sources))
      sources_read = CrystalLLM::Protocols::Responses.parse_web_sources(message)
      sources_read.map(&.url).should eq(["https://www.ruby-lang.org/en/downloads/"])
      sources_read.first.title.should eq("Downloads")
      ResponsesSpec.protocol.parse_web_sources(message).size.should eq(1)
    end

    it "reads the result of a server tool from whichever field carries it" do
      message = parse(%([
        {"type": "code_interpreter_call", "id": "ci_1", "code": "1 + 1", "outputs": [{"type": "logs", "logs": "2"}]},
        {"type": "mcp_call", "id": "mcp_1", "name": "search", "arguments": "{}", "output": "Ruby docs"},
        {"type": "image_generation_call", "id": "ig_1", "result": "BASE64"},
        {"type": "compaction", "id": "cmp_1", "encrypted_content": "OPAQUE"},
        {"type": "file_search_call", "id": "fs_1", "results": [{"file_id": "file_1"}]},
        {"type": "web_search_call", "id": "ws_1", "action": {"type": "open_page", "url": "https://example.com"}}
      ]))
      calls = message.server_tool_calls

      calls.map(&.type).should eq(%w[code_interpreter_call mcp_call image_generation_call compaction
        file_search_call web_search_call])
      calls[0].input.should eq("1 + 1")
      calls[0].result.should eq(j(%([{"type": "logs", "logs": "2"}])))
      calls[1].name.should eq("search")
      calls[1].input.should eq("{}")
      calls[1].result.should eq("Ruby docs")
      calls[2].result.should eq("BASE64")
      calls[3].result.should eq("OPAQUE")
      calls[4].result.should eq(j(%([{"file_id": "file_1"}])))
      calls[5].result.should be_nil
      CrystalLLM::Protocols::Responses.parse_web_sources(message).should be_empty
      message.raw_content.not_nil!.as_a.size.should eq(6)
    end

    it "reports a normal stop when the provider ran every tool itself" do
      message = parse(%([{"type": "web_search_call", "id": "ws_1", "status": "completed"},
                         {"type": "message", "content": [{"type": "output_text", "text": "Done"}]}]))

      message.finish_reason.should eq("stop")
      message.stopped?.should be_true
    end

    describe "with several reasoning items" do
      output = %([
        {"type": "reasoning", "id": "rs_1", "encrypted_content": "first",
         "summary": [{"type": "summary_text", "text": "Plan"}]},
        {"type": "message", "content": [{"type": "output_text", "text": "Checking."}]},
        {"type": "reasoning", "id": "rs_2", "encrypted_content": "second", "summary": []},
        {"type": "function_call", "call_id": "call_1", "name": "weather", "arguments": "{}"}
      ])

      it "keeps the raw output so each one replays with its own encrypted content" do
        message = parse(output)

        message.raw_content.should eq(j(output))
        ResponsesSpec.protocol.render_input([message]).should eq(j(output).as_a)
      end

      it "keeps no raw output for a single reasoning item" do
        message = parse(j(output).as_a.first(2).to_json)

        message.raw_content.should be_nil
        message.thinking.not_nil!.signature.should eq("first")
      end
    end

    describe "with a phased assistant message" do
      it "keeps the phase on the message and sends it back with the rebuilt turn" do
        message = parse(PHASED_OUTPUT)

        message.phase.should eq("final_answer")
        message.raw_content.should be_nil
        ResponsesSpec.protocol.render_input([message]).last.should eq(j(%({"role": "assistant",
          "content": [{"type": "output_text", "text": "Done."}], "phase": "final_answer"})))
      end

      it "keeps no phase when the provider sends a null one" do
        message = parse(phased(%({"phase": null})))

        message.phase.should be_nil
        ResponsesSpec.protocol.render_input([message]).last.as_h.has_key?("phase").should be_false
      end

      it "keeps the raw output when its messages carry different phases" do
        output = phased(insert: %({"id": "msg_0", "phase": "commentary"}))

        message = parse(output)

        message.raw_content.should eq(j(output))
      end

      it "keeps the raw output when only some of its messages carry a phase" do
        output = phased(insert: %({"id": "msg_0", "phase": null}))

        message = parse(output)

        message.raw_content.should eq(j(output))
        message.phase.should eq("final_answer")
      end

      it "reads the answer from the final answer items, keeping the commentary in content" do
        output = phased(%({"content": [{"type": "output_text", "text": "{\\"total\\":12.1}"}]}),
          insert: %({"id": "msg_0", "phase": "commentary",
                     "content": [{"type": "output_text", "text": "Reading the total."}]}))

        message = parse(output)

        message.content.should eq(%(Reading the total.\n\n{"total":12.1}))
        CrystalLLM::Protocols::Responses.parse_answer_text(message).should eq(%({"total":12.1}))
        ResponsesSpec.protocol.parse_answer_text(message).should eq(%({"total":12.1}))
      end

      it "reads the answer from the final answer items only, leaving unphased text out" do
        output = phased(%({"content": [{"type": "output_text", "text": "{\\"total\\":12.1}"}]}),
          insert: %({"id": "msg_0", "phase": null,
                     "content": [{"type": "output_text", "text": "Reading the total."}]}))

        message = parse(output)

        CrystalLLM::Protocols::Responses.parse_answer_text(message).should eq(%({"total":12.1}))
      end

      it "reads no answer from a turn that is only commentary" do
        message = parse(phased(%({"phase": "commentary"})))

        CrystalLLM::Protocols::Responses.parse_answer_text(message).should eq("")
      end

      it "leaves the answer to the content when no message carries a phase" do
        message = parse(phased(%({"phase": null}), append: %({"id": "msg_2"})))

        CrystalLLM::Protocols::Responses.parse_answer_text(message).should be_nil
      end

      it "reads no answer from a message other protocols produced" do
        message = CrystalLLM::Message.new(role: "assistant", content: "Hi",
          raw_content: j(%([{"type": "text", "text": "Hi"}])))

        CrystalLLM::Protocols::Responses.parse_answer_text(message).should be_nil
      end
    end

    it "preserves incomplete_details reason as finish_reason when present" do
      message = parse_body(%({"model": "gpt-5.6-luna", "output": [], "status": "incomplete",
                              "incomplete_details": {"reason": "max_output_tokens"}}))

      message.finish_reason.should eq("max_tokens")
    end

    it "passes on a finish reason it has no name for, in lowercase" do
      message = parse_body(%({"model": "m", "output": [], "status": "incomplete",
                              "incomplete_details": {"reason": "Policy_Violation"}}))

      message.finish_reason.should eq("policy_violation")
    end
  end

  describe "the raw content another model of the provider can read" do
    it "keeps tool search items and namespaced calls, without the reasoning" do
      items = %([{"type": "reasoning", "id": "rs_1", "encrypted_content": "x", "summary": []},
                 {"type": "tool_search_call", "id": "ts_1"},
                 {"type": "tool_search_output", "tools": []},
                 {"type": "function_call", "call_id": "c1", "name": "lookup", "namespace": "lookup",
                  "arguments": "{}"}])
      message = CrystalLLM::Message.new(role: "assistant", content: nil, raw_content: j(items))

      ResponsesSpec.protocol.portable(message).should eq(JSON::Any.new(j(items).as_a[1..]))
    end

    it "keeps nothing of a turn that ran a server tool, or that holds nothing to keep" do
      server = CrystalLLM::Message.new(role: "assistant", content: nil,
        raw_content: j(%([{"type": "tool_search_call", "id": "ts_1"}, {"type": "web_search_call", "id": "ws_1"}])))
      plain = CrystalLLM::Message.new(role: "assistant", content: "Hi",
        raw_content: j(%([{"type": "message", "content": []}, {"type": "reasoning"}])))
      compaction = CrystalLLM::Message.new(role: "assistant", content: nil,
        raw_content: j(%({"object": "response.compaction", "output": []})))

      ResponsesSpec.protocol.portable(server).should be_nil
      ResponsesSpec.protocol.portable(plain).should be_nil
      ResponsesSpec.protocol.portable(compaction).should be_nil
    end
  end

  describe "a complete request" do
    it "posts to the responses endpoint and reads the answer" do
      body = ResponsesSpec.body(%([{"type": "message", "content": [{"type": "output_text", "text": "Hello"}]}]),
        usage: %({"input_tokens": 5, "output_tokens": 2})).to_json
      ResponsesSpec.with_server(body) do |base, requests|
        message = ResponsesSpec.protocol(ResponsesSpec.openai(base)).complete([user("hi")],
          tools: ResponsesSpec.tools, temperature: nil)

        requests.first.method.should eq("POST")
        requests.first.resource.should eq("/v1/responses")
        requests.first.headers["Authorization"].should eq("Bearer test")
        j(requests.first.body).should eq(j(%({"model": "gpt-5.6-luna", "input": [{"role": "user",
          "content": "hi"}], "stream": false, "store": false})))
        message.content.should eq("Hello")
        message.tokens.input.should eq(5)
        message.tokens.output.should eq(2)
      end
    end

    it "raises the error a 200 response reports in its body" do
      body = %({"status": "failed", "error": {"code": "server_error", "message": "Try again"}})
      ResponsesSpec.with_server(body) do |base, _requests|
        expect_raises(CrystalLLM::ServerError, /Try again/) do
          ResponsesSpec.protocol(ResponsesSpec.openai(base)).complete([user("hi")], tools: ResponsesSpec.tools,
            temperature: nil)
        end
      end
    end
  end
end
