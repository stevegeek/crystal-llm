# ported from spec/ruby_llm/protocols/cohere/chat_spec.rb @ ruby_llm 2.3.0. Response
# fixtures are the examples published at https://docs.cohere.com/reference/chat.

require "../cohere_helper"

private def protocol
  CohereSpec.protocol
end

private def render(messages, model = CohereSpec.model, **options)
  protocol.render_payload(messages, **options, tools: CohereSpec.tools, temperature: nil, model: model)
end

private def user(content, attachments = [] of CrystalLLM::Attachment)
  CohereSpec.user(content, attachments: attachments)
end

private def caching(text : String) : Hash(String, JSON::Any)
  JSON.parse(text).as_h
end

private BODY = <<-JSON
  {"id": "c14c80c3-18eb-4519-9460-6c92edd8cfb4", "finish_reason": "COMPLETE",
   "message": {"role": "assistant",
     "content": [{"type": "text", "text": "LLMs stand for Large Language Models."}]},
   "usage": {"billed_units": {"input_tokens": 5, "output_tokens": 418},
     "tokens": {"input_tokens": 71, "output_tokens": 418}}}
  JSON

private TOOL_BODY = <<-JSON
  {"id": "9e5f00aa-bf1e-481a-abe3-0eceac18c3ec", "finish_reason": "TOOL_CALL",
   "message": {"role": "assistant",
     "tool_calls": [{"id": "query_daily_sales_report_hgxxmkby3wta", "type": "function",
       "function": {"name": "query_daily_sales_report", "arguments": "{\\"day\\": \\"2023-09-29\\"}"}}],
     "content": [{"type": "thinking",
       "thinking": "I will first find the sales summary for 29th September 2023."}]}}
  JSON

private CITED = "Both NSync and Backstreet Boys were extremely popular at the turn of the millennium. " \
                "Backstreet Boys had massive album sales across the globe."

private CITATION_BODY = <<-JSON
  {"id": "c14c80c3-18eb-4519-9460-6c92edd8cfb4", "finish_reason": "COMPLETE",
   "message": {"role": "assistant", "content": [{"type": "text", "text": #{CITED.to_json}}],
     "citations": [{"start": 36, "end": 84, "text": "extremely popular at the turn of the millennium.",
       "sources": [{"type": "document", "id": "doc:1", "document": {
         "snippet": "At the turn of the millennium three teen acts were huge in the US.",
         "title": "CSPC: NSYNC Popularity Analysis - ChartMasters",
         "url": "https://chartmasters.org/nsync"}}]}]}}
  JSON

# Parses *body* after the block changed it.
private def parse(body : String = BODY, & : JSON::Any ->) : CrystalLLM::Message
  data = JSON.parse(body)
  yield data
  protocol.parse_completion_body(data, raw: nil).not_nil!
end

private def parse(body : String = BODY) : CrystalLLM::Message
  parse(body) { }
end

describe CrystalLLM::Protocols::Cohere::Chat do
  it "turns an unmapped finish reason into a lowercase String" do
    protocol.normalize_finish_reason("ERROR_TOXIC").should eq("error_toxic")
    protocol.normalize_finish_reason(JSON::Any.new("STOP_SEQUENCE")).should eq("stop")
    protocol.normalize_finish_reason(nil).should be_nil
    protocol.finish_reasons["MAX_TOKENS"].should eq("max_tokens")
  end

  describe "caching" do
    it "raises for options Cohere cannot carry" do
      expect_raises(ArgumentError, /does not accept ttl/) { render([user("Hi")], caching: caching(%({"ttl": "1h"}))) }
      expect_raises(ArgumentError, /does not accept id/) { render([user("Hi")], caching: caching(%({"id": "abc"}))) }
    end

    it "allows bare caching, which Cohere does on its own" do
      render([user("Hi")], caching: caching("{}")).has_key?("caching").should be_false
    end

    it "keeps only an explicit cache id on a fallback" do
      protocol.fallback_caching(caching(%({"ttl": "1h", "id": "abc"}))).should eq(caching(%({"id": "abc"})))
      protocol.cache_key?.should be_false
    end
  end

  describe "#completion_url" do
    it "posts to the v2 chat endpoint" do
      protocol.completion_url.should eq("v2/chat")
    end
  end

  describe "#render_payload" do
    it "renders roles with content blocks" do
      payload = render([CrystalLLM::Message.new(role: "system", content: "Be brief."), user("Tell me about LLMs")])

      payload.should eq(JSON.parse(<<-JSON).as_h)
        {"model": "command-a-plus-05-2026",
         "messages": [{"role": "system", "content": [{"type": "text", "text": "Be brief."}]},
                      {"role": "user", "content": [{"type": "text", "text": "Tell me about LLMs"}]}],
         "stream": false}
        JSON
    end

    it "renders sampling and length controls" do
      payload = protocol.render_payload([user("Hi")], tools: CohereSpec.tools, temperature: 0.2,
        model: CohereSpec.model, max_output_tokens: 512_i64)

      payload["temperature"].should eq(0.2)
      payload["max_tokens"].should eq(512)
    end

    it "omits temperature when the request leaves it unset" do
      render([user("Hi")]).has_key?("temperature").should be_false
    end

    it "renders a bare JSON schema under json_schema" do
      schema = JSON.parse(%({"name": "person", "strict": true,
        "schema": {"type": "object", "strict": true, "properties": {"name": {"type": "string"}}}})).as_h

      payload = render([user("Generate a JSON person")], schema: schema)

      payload["response_format"].should eq(JSON.parse(
        %({"type": "json_object", "json_schema": {"type": "object", "properties": {"name": {"type": "string"}}}})))
      schema["schema"].as_h.has_key?("strict").should be_true
    end

    it "enables thinking with a token budget" do
      payload = render([user("Hi")], CohereSpec.model("command-a-reasoning-08-2025"),
        thinking: CrystalLLM::Thinking::Config.new(budget: 500))

      payload["thinking"].should eq(JSON.parse(%({"type": "enabled", "token_budget": 500})))
    end

    it "disables the default reasoning of thinking models" do
      payload = render([user("Hi")], CohereSpec.model("command-a-reasoning-08-2025"),
        thinking: CrystalLLM::Thinking::Config.new(effort: :none))

      payload["thinking"].should eq(JSON.parse(%({"type": "disabled"})))
    end

    it "sends thinking on models the registry does not list as reasoning models" do
      payload = render([user("Hi")], CohereSpec.model("command-a-03-2025"),
        thinking: CrystalLLM::Thinking::Config.new(budget: 500))

      payload["thinking"].should eq(JSON.parse(%({"type": "enabled", "token_budget": 500})))
    end

    it "enables thinking without a budget when none was given" do
      payload = render([user("Hi")], thinking: CrystalLLM::Thinking::Config.new(effort: :high))

      payload["thinking"].should eq(JSON.parse(%({"type": "enabled"})))
      render([user("Hi")], thinking: CrystalLLM::Thinking::Config.new).has_key?("thinking").should be_false
    end

    it "lifts text attachments into documents when citations are on" do
      payload = render([user("Who created Ruby?", [CohereSpec.text_file])], citations: true)

      documents = payload["documents"].as_a
      documents.size.should eq(1)
      documents.first["id"].should eq("doc:0")
      documents.first["data"]["title"].should eq("facts.txt")
      payload["messages"][0]["content"].should eq(JSON.parse(%([{"type": "text", "text": "Who created Ruby?"}])))
    end

    it "inlines text attachments when citations are off" do
      payload = render([user("Who created Ruby?", [CohereSpec.text_file])])

      payload.has_key?("documents").should be_false
      payload["messages"][0]["content"].as_a.size.should eq(2)
    end

    it "warns when the registry does not list citations for the model" do
      model = CrystalLLM::Model.build(id: "command-old", provider: "cohere")

      log = capture_log { render([user("Hi")], model, citations: true) }

      log.should contain("command-old does not support citations according to the model registry")
    end

    it "renders tools and the choices Cohere takes" do
      tool = CohereSpec::Tool.new("weather", "Looks up the weather")
      payload = protocol.render_payload([user("Hi")], tools: CohereSpec.tools(tool), temperature: nil,
        model: CohereSpec.model, tool_prefs: JSON.parse(%({"choice": "required", "calls": "one"})).as_h)

      payload["tools"][0]["function"]["name"].should eq("weather")
      payload["tool_choice"].should eq("REQUIRED")
      payload.has_key?("parallel_tool_calls").should be_false

      auto = protocol.render_payload([user("Hi")], tools: CohereSpec.tools(tool), temperature: nil,
        model: CohereSpec.model, tool_prefs: JSON.parse(%({"choice": "auto"})).as_h)
      auto.has_key?("tool_choice").should be_false
      render([user("Hi")], tool_prefs: JSON.parse(%({"choice": "required"})).as_h).has_key?("tools").should be_false
    end

    # An assistant turn that only calls tools has an empty content, as in
    # ruby_llm, which Cohere receives as an empty text block.
    it "renders an assistant turn without its tool plan, and a tool result by the provider's id" do
      call = CrystalLLM::ToolCall.new(id: "call_1", provider_call_id: "weather_abc", name: "weather",
        arguments: {"city" => JSON::Any.new("Berlin")})
      assistant = CrystalLLM::Message.new(role: "assistant", content: nil, tool_calls: {"call_1" => call},
        thinking: CrystalLLM::Thinking.new(text: "I will call weather."))
      result = CrystalLLM::Message.new(role: "tool", content: "Sunny", tool_call_id: "call_1",
        provider_call_id: "weather_abc")
      answer = CrystalLLM::Message.new(role: "assistant", content: "It is sunny.")

      messages = render([user("Weather?"), assistant, result, answer])["messages"].as_a

      messages[1].should eq(JSON.parse(<<-JSON))
        {"role": "assistant", "content": [{"type": "text", "text": ""}],
         "tool_calls": [{"id": "weather_abc", "type": "function",
          "function": {"name": "weather", "arguments": "{\\"city\\":\\"Berlin\\"}"}}]}
        JSON
      messages[2].should eq(JSON.parse(%({"role": "tool", "tool_call_id": "weather_abc", "content": "Sunny"})))
      messages[3].should eq(JSON.parse(
        %({"role": "assistant", "content": [{"type": "text", "text": "It is sunny."}]})))
    end
  end

  describe "#parse_completion_body" do
    it "builds an assistant message from the response" do
      message = parse

      message.role.should eq("assistant")
      message.content.should eq("LLMs stand for Large Language Models.")
      message.finish_reason.should eq("stop")
      message.stopped?.should be_true
    end

    it "reports the units Cohere bills, not the tokens the model processed" do
      message = parse

      message.tokens.input.should eq(5)
      message.tokens.output.should eq(418)
      message.tokens.thinking.should be_nil
    end

    it "reports reasoning tokens without changing the billed units or cost" do
      message = parse do |body|
        body.as_h["usage"] = JSON.parse(%({"billed_units": {"input_tokens": 26, "output_tokens": 165},
          "tokens": {"input_tokens": 1431, "output_tokens": 170, "reasoning_tokens": 143}, "cached_tokens": 1344}))
      end
      billed_cost = CohereSpec.model.cost_for(CrystalLLM::Tokens.new(input: 26, output: 165))

      message.tokens.input.should eq(26)
      message.tokens.output.should eq(165)
      message.tokens.thinking.should eq(143)
      message.tokens.cache_read.should be_nil
      message.cost(model: CohereSpec.model).to_h.should eq(billed_cost.to_h)
    end

    it "preserves an explicitly reported zero reasoning count" do
      message = parse { |body| body["usage"]["tokens"].as_h["reasoning_tokens"] = JSON::Any.new(0_i64) }

      message.tokens.thinking.should eq(0)
    end

    it "names the requested model, which the response body omits" do
      parse.model.should eq("command-a-plus-05-2026")
      CohereSpec.protocol(nil).parse_completion_body(JSON.parse(BODY), raw: nil).not_nil!.model.should be_nil
    end

    it "falls back to the processed tokens when Cohere reports no billed units" do
      message = parse { |body| body["usage"].as_h.delete("billed_units") }

      message.tokens.input.should eq(71)
      message.tokens.output.should eq(418)
    end

    describe "when the reply hit the prompt cache" do
      usage = %({"billed_units": {"input_tokens": 8, "output_tokens": 8},
        "tokens": {"input_tokens": 503, "output_tokens": 11}, "cached_tokens": 448})

      it "reports the billed units without the cache hits Cohere does not bill" do
        message = parse { |body| body.as_h["usage"] = JSON.parse(usage) }

        message.tokens.input.should eq(8)
        message.tokens.output.should eq(8)
        message.tokens.cache_read.should be_nil
      end

      it "has a cost, which is what Cohere bills for it" do
        message = parse { |body| body.as_h["usage"] = JSON.parse(usage) }

        message.cost(model: CohereSpec.model("command-a-03-2025")).total.not_nil!.should be_close(0.0001, 0.0000001)
      end
    end

    it "raises a generation that ended in an error" do
      error = expect_raises(CrystalLLM::ServerError, "The generation failed due to an internal error") do
        parse { |body| body.as_h["finish_reason"] = JSON::Any.new("ERROR") }
      end
      error.response.should be_nil
    end

    it "carries the response of a generation that ended in an error" do
      response = CohereSpec.response(JSON.parse(%({"finish_reason": "ERROR"})))

      error = expect_raises(CrystalLLM::ServerError) do
        protocol.parse_completion_body(response.body, raw: response)
      end
      error.response.should eq(response)
    end

    it "reads a response without a message as an empty answer" do
      message = protocol.parse_completion_body(JSON.parse(%({"finish_reason": "COMPLETE"})), raw: nil).not_nil!

      message.content.should eq("")
      message.citations.should be_empty
      message.tool_calls.should be_empty
    end
  end

  describe "thinking and tool calls" do
    it "parses tool calls keyed by id" do
      message = parse(TOOL_BODY)

      message.tool_calls.keys.should eq(["query_daily_sales_report_hgxxmkby3wta"])
      message.tool_calls.values.first.name.should eq("query_daily_sales_report")
      message.tool_calls.values.first.arguments.should eq({"day" => JSON::Any.new("2023-09-29")})
      message.tool_call_stop?.should be_true
    end

    it "parses thinking blocks" do
      parse(TOOL_BODY).thinking.not_nil!.text
        .should eq("I will first find the sales summary for 29th September 2023.")
    end

    it "falls back to the tool plan when there is no thinking block" do
      message = parse(TOOL_BODY) do |body|
        body["message"].as_h.delete("content")
        body["message"].as_h["tool_plan"] = JSON::Any.new("I will use the query_daily_sales_report tool.")
      end

      message.thinking.not_nil!.text.should eq("I will use the query_daily_sales_report tool.")
    end
  end

  describe "citations" do
    it "maps citations onto spans of the response content" do
      message = parse(CITATION_BODY)
      citation = message.citations.first

      message.content.not_nil![citation.start_index.not_nil!...citation.end_index.not_nil!].should eq(citation.text)
    end

    it "normalizes the cited source" do
      citation = parse(CITATION_BODY).citations.first

      citation.title.should eq("CSPC: NSYNC Popularity Analysis - ChartMasters")
      citation.cited_text.should eq("At the turn of the millennium three teen acts were huge in the US.")
      citation.url.should eq("https://chartmasters.org/nsync")
      citation.source_index.should eq(1)
    end

    it "accepts URL schemes regardless of case" do
      message = parse(CITATION_BODY) do |body|
        body["message"]["citations"][0]["sources"][0]["document"].as_h["url"] =
          JSON::Any.new("HTTPS://example.com/source")
      end

      message.citations.first.url.should eq("HTTPS://example.com/source")
    end

    it "leaves out a URL that is not a web address" do
      message = parse(CITATION_BODY) do |body|
        body["message"]["citations"][0]["sources"][0]["document"].as_h["url"] = JSON::Any.new("file:///etc/hosts")
      end

      message.citations.first.url.should be_nil
    end

    it "keeps the id of a cited tool output as its source_id" do
      message = parse(CITATION_BODY) do |body|
        body["message"]["citations"][0].as_h["sources"] = JSON.parse(%([{"type": "tool",
          "id": "gid://app/Document/42", "tool_output": {"title": "Q4 Report", "text": "Revenue grew 12%.",
          "url": "https://example.com/q4"}}]))
      end
      citation = message.citations.first

      citation.url.should eq("https://example.com/q4")
      citation.source_id.should eq("gid://app/Document/42")
      citation.title.should eq("Q4 Report")
      citation.cited_text.should eq("Revenue grew 12%.")
      citation.source_index.should be_nil
    end

    it "leaves source_id unset for cited documents" do
      citation = parse(CITATION_BODY).citations.first

      citation.source_id.should be_nil
      citation.source_index.should eq(1)
    end

    it "offsets spans by the text blocks that came before" do
      message = parse(CITATION_BODY) do |body|
        body["message"]["content"].as_a.unshift(JSON.parse(%({"type": "text", "text": "Answer: "})))
        body["message"]["citations"][0].as_h["content_index"] = JSON::Any.new(1_i64)
      end
      citation = message.citations.first

      message.content.not_nil![citation.start_index.not_nil!...citation.end_index.not_nil!].should eq(citation.text)
    end

    it "leaves thinking citations without a span into the content" do
      message = parse(CITATION_BODY) do |body|
        body["message"]["citations"][0].as_h["type"] = JSON::Any.new("THINKING_CONTENT")
      end
      citation = message.citations.first

      citation.start_index.should be_nil
      citation.end_index.should be_nil
      citation.text.should eq("extremely popular at the turn of the millennium.")
    end

    it "reads a citation without sources" do
      citation = protocol.parse_citation(JSON.parse(%({"start": 1, "end": 2, "text": "x"})))

      citation.title.should be_nil
      citation.start_index.should be_nil
      citation.text.should eq("x")
    end
  end

  describe "#complete" do
    it "posts the conversation and reads the answer and its usage" do
      CohereSpec.with_server(FakeLLM.json(BODY)) do |provider, requests|
        message = provider.complete([user("Tell me about LLMs")], tools: CohereSpec.tools, temperature: nil,
          model: CohereSpec.model)

        requests.first.resource.should eq("/v2/chat")
        requests.first.headers["Authorization"].should eq("Bearer test-key")
        JSON.parse(requests.first.body)["stream"].should eq(false)
        message.content.should eq("LLMs stand for Large Language Models.")
        message.tokens.input.should eq(5)
      end
    end

    # From spec/ruby_llm/protocols/chat_completions/request_shapes_spec.rb.
    it "describes a refused conversation without its contents" do
      call = CrystalLLM::ToolCall.new(id: "secret-call-1", name: "lookup",
        arguments: {"query" => JSON::Any.new("secret argument")})
      messages = [
        CrystalLLM::Message.new(role: "system", content: "secret instructions"),
        user("secret question", attachments: [CohereSpec.image]),
        CrystalLLM::Message.new(role: "assistant", content: nil, tool_calls: {"secret-call-1" => call}),
        CrystalLLM::Message.new(role: "tool", content: "secret result", tool_call_id: "secret-call-1"),
        CrystalLLM::Message.new(role: "assistant", content: "secret answer"),
        user("secret follow-up"),
      ]
      CohereSpec.with_server(FakeLLM.json(%({"message": "refused"}), status: 400)) do |provider, _|
        error = expect_raises(CrystalLLM::BadRequestError) do
          provider.complete(messages, tools: CohereSpec.tools, temperature: nil, model: CohereSpec.model)
        end
        shape = error.request_shape.not_nil!

        shape.turns.map(&.to_s).should eq(["#0 system: text (19 chars)",
                                           "#1 user: text (15 chars), image/png (15941 bytes)",
                                           "#2 assistant: text (0 chars), call lookup (args 27 chars)",
                                           "#3 tool: result lookup (13 chars)",
                                           "#4 assistant: text (13 chars)", "#5 user: text (16 chars)"])
        shape.problems.should be_empty
        (shape.to_s + shape.to_h.to_json + shape.inspect).should_not contain("secret")
      end
    end

    it "describes the request behind a failed completion" do
      CohereSpec.with_server(FakeLLM.json(%({"message": "invalid request: model not found"}), status: 400)) do |provider, _|
        error = expect_raises(CrystalLLM::BadRequestError, /model not found/) do
          provider.complete([user("Hi")], tools: CohereSpec.tools, temperature: nil, model: CohereSpec.model)
        end
        error.request_shape.not_nil!.turns.size.should eq(1)
      end
    end
  end
end
