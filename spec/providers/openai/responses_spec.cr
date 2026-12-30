# ported from spec/ruby_llm/providers/openai/responses_spec.rb @ ruby_llm 2.3.0, with the
# token counting examples of spec/ruby_llm/protocols/responses/tools_tool_search_spec.rb
#
# Compaction has no spec of its own upstream beyond recorded live calls; the
# examples here reproduce the request and the response offline.
require "../../protocols/responses_helper"

private def j(text : String) : JSON::Any
  ResponsesSpec.json(text)
end

private def user(content : String) : CrystalLLM::Message
  ResponsesSpec.user(content)
end

private def counted(messages : Array(CrystalLLM::Message), tools = ResponsesSpec.tools) : JSON::Any
  sent = nil
  ResponsesSpec.with_server(%({"object": "response.input_tokens", "input_tokens": 7})) do |base, requests|
    ResponsesSpec.openai(base).count_tokens(messages, model: ResponsesSpec.model, tools: tools).should eq(7)
    sent = j(requests.first.body)
  end
  sent.not_nil!
end

private COMPACTION = %({"id": "resp_1", "object": "response.compaction", "created_at": 1700000000,
  "output": [{"type": "message", "role": "user", "content": [{"type": "input_text", "text": "old question"}]},
             {"type": "compaction", "id": "cmp_1", "encrypted_content": "OPAQUE"}],
  "usage": {"input_tokens": 120, "output_tokens": 30, "input_tokens_details": {"cached_tokens": 20}}})

describe CrystalLLM::Providers::OpenAI::Responses do
  it "is OpenAI's default protocol, beside its files and decisions protocols" do
    protocols = CrystalLLM::Providers::OpenAI.protocols

    protocols.keys.first.should eq("responses")
    CrystalLLM::Providers::OpenAI.default_protocol.should eq("responses")
    protocols["responses"].new(ResponsesSpec.openai).should be_a(CrystalLLM::Providers::OpenAI::Responses)
    protocols["files"].should eq(CrystalLLM::Protocols::OpenAI::Files)
    protocols["decisions"].should eq(CrystalLLM::Protocols::OpenAI::Decisions)
    ResponsesSpec.openai.files?.should be_true
  end

  it "fetches document URLs and asks for web search sources, which the wire format alone does not" do
    ResponsesSpec.protocol.document_urls?.should be_true
    ResponsesSpec.protocol.web_search_sources?.should be_true
    ResponsesSpec.plain_protocol.document_urls?.should be_false
    ResponsesSpec.plain_protocol.web_search_sources?.should be_false
  end

  it "runs stateless without the include value that some OpenAI models reject" do
    payload = ResponsesSpec.protocol(model: ResponsesSpec.model("gpt-4o-mini")).render([user("Hello")],
      tools: ResponsesSpec.tools, temperature: nil)

    payload["store"].should eq(false)
    payload.has_key?("include").should be_false
  end

  describe "token counting" do
    it "returns the provider count through the registered Responses protocol" do
      ResponsesSpec.with_server(%({"object": "response.input_tokens", "input_tokens": 42})) do |base, requests|
        count = ResponsesSpec.openai(base).count_tokens([user("Hello")], model: ResponsesSpec.model)

        count.should eq(42)
        requests.first.method.should eq("POST")
        requests.first.resource.should eq("/v1/responses/input_tokens")
        j(requests.first.body).should eq(j(%({"model": "gpt-5.6-luna",
                                             "input": [{"role": "user", "content": "Hello"}]})))
      end
    end

    it "counts instructions, function tools, schemas and reasoning without generation-only options" do
      weather = ResponsesSpec.tool("weather", "Looks up weather")
      schema = j(%({"name": "answer", "strict": true,
                    "schema": {"type": "object", "properties": {"answer": {"type": "string"}}}})).as_h
      messages = [CrystalLLM::Message.new(role: "system", content: "Be concise."), user("Weather?")]

      payload = JSON::Any.new(ResponsesSpec.protocol.render_count_tokens_payload(messages,
        tools: ResponsesSpec.tools(weather), model: ResponsesSpec.model,
        tool_prefs: j(%({"choice": "required", "calls": "one"})).as_h, schema: schema,
        thinking: CrystalLLM::Thinking::Config.new(effort: :low), caching: j(%({"key": "weather"})).as_h))

      payload.should eq(j(%({
        "model": "gpt-5.6-luna", "input": [{"role": "user", "content": "Weather?"}],
        "instructions": "Be concise.",
        "tools": [{"type": "function", "name": "weather", "description": "Looks up weather",
                   "parameters": {"type": "object"}, "strict": false}],
        "tool_choice": "required", "parallel_tool_calls": false,
        "text": {"format": {"type": "json_schema", "name": "answer",
                            "schema": {"type": "object", "properties": {"answer": {"type": "string"}}},
                            "strict": true}},
        "reasoning": {"effort": "low"}
      })))
      payload.as_h.keys.sort!.should eq(%w[input instructions model parallel_tool_calls reasoning text tool_choice
        tools])
    end

    it "keeps file references and image inputs in the counting payload" do
      file = CrystalLLM::UploadedFile.new(id: "file_123", filename: "proposal.pdf", mime_type: "application/pdf")
      image = Path[ResponsesSpec::FIXTURES, "ruby.png"]
      message = CrystalLLM::Message.new(role: "user", content: "Compare these", attachments: [file, image])

      payload = ResponsesSpec.protocol.render_count_tokens_payload([message], tools: ResponsesSpec.tools,
        model: ResponsesSpec.model)
      content = payload["input"][0]["content"].as_a

      content[0].should eq(j(%({"type": "input_text", "text": "Compare these"})))
      content[1].should eq(j(%({"type": "input_file", "file_id": "file_123"})))
      content[2]["type"].should eq("input_image")
      content[2]["image_url"].as_s.should start_with("data:image/png;base64,")
    end

    it "does not enable OpenAI token counting on the wire format alone" do
      ResponsesSpec.with_server(%({"input_tokens": 42})) do |base, requests|
        protocol = ResponsesSpec.plain_protocol(ResponsesSpec.other(base))

        expect_raises(CrystalLLM::Error, "Other doesn't support token counting") do
          protocol.count_tokens([] of CrystalLLM::Message, tools: ResponsesSpec.tools)
        end
        requests.should be_empty
      end
    end

    {% for dialect in %w[Azure XAI DeepSeek] %}
      it "does not enable OpenAI token counting on {{ dialect.id }}" do
        ResponsesSpec.with_server(%({"input_tokens": 42})) do |base, requests|
          protocol = CrystalLLM::Providers::{{ dialect.id }}::Responses.new(ResponsesSpec.other(base), ResponsesSpec.model)

          expect_raises(CrystalLLM::Error, "Other doesn't support token counting") do
            protocol.count_tokens([] of CrystalLLM::Message, tools: ResponsesSpec.tools)
          end
          requests.should be_empty
        end
      end
    {% end %}

    it "counts deferred tools next to the tool_search tool" do
      sent = counted([user("hi")], ResponsesSpec.tools(ResponsesSpec.tool("weather_lookup", deferred: true)))

      sent["tools"].as_a.map(&.["type"]).should eq(%w[function tool_search])
    end

    it "counts a history without search items once no search tool is declared" do
      history = CrystalLLM::Message.new(role: "assistant", content: nil,
        raw_content: j(%([{"type": "tool_search_call", "call_id": "s1", "arguments": {}}])))

      sent = counted([history, user("hi")])

      sent["input"].as_a.map { |item| item["type"]? || item["role"] }.should eq(%w[user])
    end

    it "claims the error of a count the provider refused" do
      ResponsesSpec.with_server(%({"error": {"message": "Bad input"}}), status: 400) do |base, _requests|
        error = expect_raises(CrystalLLM::BadRequestError, "Bad input") do
          ResponsesSpec.openai(base).count_tokens([user("Hello")], model: ResponsesSpec.model)
        end

        error.request_payload.not_nil!.keys.should eq(%w[model input])
        error.request_shape.not_nil!.turns.size.should eq(1)
      end
    end
  end

  describe "compaction" do
    it "asks the compact endpoint to compact a conversation" do
      messages = [
        CrystalLLM::Message.new(role: "system", content: "Be brief.").cache_until_here,
        user("old question").cache_until_here,
        CrystalLLM::Message.new(role: "assistant", content: "old answer"),
      ]
      ResponsesSpec.with_server(COMPACTION) do |base, requests|
        message = ResponsesSpec.openai(base).compact(messages, model: ResponsesSpec.model)

        requests.first.method.should eq("POST")
        requests.first.resource.should eq("/v1/responses/compact")
        j(requests.first.body).should eq(j(%({"model": "gpt-5.6-luna", "input": [
          {"role": "user", "content": "old question"},
          {"role": "assistant", "content": [{"type": "output_text", "text": "old answer"}]}],
          "instructions": "Be brief."})))
        message.role.should eq("assistant")
        message.content.should eq("")
        message.model.should eq("gpt-5.6-luna")
        message.finish_reason.should eq("stop")
        message.raw_content.should eq(JSON::Any.new(j(COMPACTION).as_h.merge(
          {CrystalLLM::Message::COMPACTION => j("{}")})))
        message.compaction?.should be_true
        message.raw.should be_a(CrystalLLM::Transport::Response)
        message.tokens.input.should eq(100)
        message.tokens.output.should eq(30)
        message.tokens.cache_read.should eq(20)
      end
    end

    it "replaces everything before the compaction with its output in later requests" do
      compaction = CrystalLLM::Message.new(role: "assistant", content: "", raw_content: j(COMPACTION))
      messages = [user("old question"), CrystalLLM::Message.new(role: "assistant", content: "old answer"),
                  compaction, user("new question")]

      input = ResponsesSpec.render_payload(messages)["input"]

      input.should eq(JSON::Any.new(j(COMPACTION)["output"].as_a + [j(%({"role": "user", "content": "new question"}))]))
    end

    it "renders the payload without instructions when there are none" do
      payload = ResponsesSpec.protocol.render_compaction_payload([user("old question")])

      payload.keys.should eq(%w[model input])
      ResponsesSpec.protocol.compaction_url.should eq("responses/compact")
    end

    it "raises for a response that is no compaction" do
      [%({"object": "response", "output": []}), %({"object": "response.compaction", "output": "none"})].each do |body|
        response = CrystalLLM::Transport::Response.new(status: 200, body: j(body))

        error = expect_raises(CrystalLLM::Error, "The provider returned an invalid compaction response") do
          ResponsesSpec.protocol.parse_compaction_response(response)
        end
        error.response.should be(response)
      end
    end

    it "describes a compaction request the provider refused" do
      ResponsesSpec.with_server(%({"error": {"message": "Too long"}}), status: 400) do |base, _requests|
        error = expect_raises(CrystalLLM::BadRequestError, "Too long") do
          ResponsesSpec.openai(base).compact([user("old question")], model: ResponsesSpec.model)
        end

        error.request_shape.not_nil!.turns.map(&.role).should eq(%w[user])
      end
    end

    it "is not offered by the wire format alone" do
      expect_raises(CrystalLLM::Error, /Other doesn't support/) do
        ResponsesSpec.plain_protocol.compact([user("old question")])
      end
    end
  end
end
