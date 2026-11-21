# ported from spec/ruby_llm/protocols/gemini/chat_spec.rb @ ruby_llm 2.2.3.

require "../../spec_helper"
require "../../support/gemini_provider"

# Reads the private chat helpers.
private class ChatSpecProtocol < CrystalLLM::Protocols::Gemini
  def messages_rendered(messages : Array(CrystalLLM::Message)) : Array(JSON::Any)
    render_messages(messages)
  end

  def system_instruction(messages : Array(CrystalLLM::Message)) : JSON::Any?
    render_system_instruction(messages)
  end

  def citations(data : JSON::Any, parts : Array(JSON::Any)) : Array(CrystalLLM::Citation)
    parse_citations(data, parts)
  end

  def content(data : JSON::Any) : {String?, Array(CrystalLLM::Attachment)}
    parse_content(data)
  end

  def thought_signature(parts : Array(JSON::Any)) : String?
    parse_thought_signature(parts)
  end

  def completion_response(response : CrystalLLM::Transport::Response) : CrystalLLM::Message
    parse_completion_response(response)
  end

  def file_references? : Bool
    provider_file_references?
  end

  def upload_threshold : Float64
    default_large_file_upload_threshold
  end

  def file_attachable?(attachment : CrystalLLM::Attachment) : Bool
    provider_file_attachable?(attachment)
  end
end

# A provider whose slug is Vertex AI's. It subclasses Provider, not
# Providers::Gemini, which would make the Gemini provider a virtual type.
private class VertexAI < CrystalLLM::Provider
  protocol :gemini, CrystalLLM::Protocols::Gemini

  def api_base : String
    "http://127.0.0.1:9/v1"
  end
end

private def protocol(model : CrystalLLM::Model? = GeminiSpec.model,
                     provider : CrystalLLM::Provider = GeminiSpec.provider) : ChatSpecProtocol
  ChatSpecProtocol.new(provider, model)
end

private def json(text : String) : JSON::Any
  JSON.parse(text)
end

# What a rendered value is on the wire.
private def wire(value) : JSON::Any
  JSON.parse(value.to_json)
end

private def message(role : String, content : String? = nil, **options) : CrystalLLM::Message
  CrystalLLM::Message.new(**options, role: role, content: content)
end

private def usage(provider : String = "gemini", model : String = "gemini-2.5-flash") : CrystalLLM::Accounting::Usage::Entry
  CrystalLLM::Accounting::Usage::Entry.new(operation: "chat", provider: provider, model: model, status: "succeeded")
end

private def tool_call(id : String, name : String, arguments = {} of String => JSON::Any,
                      thought_signature : String? = nil) : CrystalLLM::ToolCall
  CrystalLLM::ToolCall.new(id: id, name: name, arguments: CrystalLLM::Support::JSONValue.any(arguments).as_h,
    thought_signature: thought_signature)
end

private def tool_calls(*calls : CrystalLLM::ToolCall) : Hash(String, CrystalLLM::ToolCall)
  calls.to_h { |call| {call.id.not_nil!, call} }
end

private def render(messages : Array(CrystalLLM::Message) = [] of CrystalLLM::Message, *,
                   model : CrystalLLM::Model = GeminiSpec.model,
                   tools : Hash(String, CrystalLLM::Tool) = GeminiSpec.tools, temperature : Float64? = nil,
                   schema : JSON::Any? = nil, thinking : CrystalLLM::Thinking::Config? = nil,
                   citations : Bool = false, caching : CrystalLLM::Protocol::Caching = nil,
                   tool_prefs : JSON::Any? = nil, max_output_tokens : Int64? = nil) : JSON::Any
  wire(protocol(model).render_payload(messages, tools: tools, temperature: temperature, model: model,
    schema: schema.try(&.as_h), thinking: thinking, citations: citations, caching: caching,
    tool_prefs: tool_prefs.try(&.as_h), max_output_tokens: max_output_tokens))
end

private def parse(body : String) : CrystalLLM::Message
  protocol.completion_response(GeminiSpec.response(json(body)))
end

describe CrystalLLM::Protocols::Gemini::Chat do
  describe "#render_payload" do
    schema = json(%({"name": "response", "schema": {"type": "object", "properties": {"result": {"type": "string"}}},
      "strict": true}))

    it "renders system messages as systemInstruction" do
      messages = [message("user", "Hi"), message("system", "Be brief.")]

      payload = render(messages)

      payload["systemInstruction"].should eq(json(%({"parts": [{"text": "Be brief."}]})))
      payload["contents"].as_a.map(&.["role"]).should eq(["user"])
    end

    it "sends responseJsonSchema whatever the model is named" do
      %w[gemini-2.5-flash gemini-flash-latest gemini-pro-latest gemini-flash-lite-latest gemini-3.6-flash].each do |id|
        payload = render(model: GeminiSpec.model(id), schema: schema)

        payload["generationConfig"]["responseJsonSchema"].should eq(
          json(%({"type": "object", "properties": {"result": {"type": "string"}}})))
        payload["generationConfig"].as_h.has_key?("responseSchema").should be_false
      end
    end

    it "strips strict, which Gemini has no field for" do
      wrapped_schema = json(%({"name": "PersonSchema", "schema": {"type": "object",
        "properties": {"result": {"type": "string"}}, "strict": true}}))

      payload = render(model: GeminiSpec.model("gemini-flash-latest"), schema: wrapped_schema)

      payload["generationConfig"]["responseJsonSchema"].should eq(
        json(%({"type": "object", "properties": {"result": {"type": "string"}}})))
    end

    it "keeps the JSON Schema keywords the old conversion dropped" do
      rich_schema = json(<<-JSON)
        {"name": "contact", "schema": {
          "type": "object",
          "additionalProperties": false,
          "$defs": {"Tag": {"type": "string"}},
          "properties": {
            "name": {"type": "string", "pattern": "^[A-Z][a-z]+$", "minLength": 2},
            "kind": {"const": "person"},
            "contact": {"anyOf": [{"type": "string", "format": "email"}, {"type": "integer", "minimum": 1}]},
            "tags": {"type": "array", "items": {"$ref": "#/$defs/Tag"}, "default": []}
          },
          "required": ["name", "kind", "contact"]
        }}
        JSON

      rendered = render(model: GeminiSpec.model("gemini-flash-latest"),
        schema: rich_schema)["generationConfig"]["responseJsonSchema"]

      rendered["additionalProperties"].should eq(JSON::Any.new(false))
      rendered["$defs"].should eq(json(%({"Tag": {"type": "string"}})))
      rendered["properties"]["name"].should eq(json(%({"type": "string", "pattern": "^[A-Z][a-z]+$", "minLength": 2})))
      rendered["properties"]["kind"].should eq(json(%({"const": "person"})))
      rendered["properties"]["contact"]["anyOf"].as_a.size.should eq(2)
      rendered["properties"]["tags"]["items"].should eq(json(%({"$ref": "#/$defs/Tag"})))
      rendered["properties"]["tags"]["default"].should eq(json("[]"))
    end

    # Carried over from the 1.16 Crystal spec.
    it "renders a user message with the temperature and nothing else" do
      payload = render([message("user", "hi")], temperature: 0.7)

      payload.as_h.keys.should eq(%w[contents generationConfig])
      payload["generationConfig"].should eq(json(%({"temperature": 0.7})))
      payload["contents"].should eq(json(%([{"role": "user", "parts": [{"text": "hi"}]}])))
    end

    # Carried over from the 1.16 Crystal spec.
    it "omits the temperature and the output limit when they are nil, and sends them when set" do
      render([message("user", "hi")])["generationConfig"].should eq(json("{}"))

      config = render([message("user", "hi")], temperature: 0.2, max_output_tokens: 256_i64)["generationConfig"]
      config.should eq(json(%({"temperature": 0.2, "maxOutputTokens": 256})))
    end

    # Carried over from the 1.16 Crystal spec.
    it "renders tools, and a tool choice as toolConfig" do
      tools = GeminiSpec.tools(GeminiSpec::Tool.new("search", "Search the web"))

      specific = render([message("user", "hi")], tools: tools, tool_prefs: json(%({"choice": "search", "calls": "one"})))
      auto = render([message("user", "hi")], tools: tools, tool_prefs: json(%({"choice": "auto", "calls": null})))
      unset = render([message("user", "hi")], tools: tools)

      specific["tools"][0]["functionDeclarations"][0]["name"].should eq("search")
      specific["toolConfig"].should eq(
        json(%({"functionCallingConfig": {"mode": "any", "allowedFunctionNames": ["search"]}})))
      auto["toolConfig"].should eq(json(%({"functionCallingConfig": {"mode": "auto"}})))
      unset.as_h.has_key?("toolConfig").should be_false
    end

    # Addition: a tool choice without tools sends neither.
    it "sends no tools and no tool choice without tools" do
      payload = render([message("user", "hi")], tool_prefs: json(%({"choice": "required"})))

      payload.as_h.has_key?("tools").should be_false
      payload.as_h.has_key?("toolConfig").should be_false
    end

    # Carried over from the 1.16 Crystal spec.
    it "adds a thinkingConfig when thinking is enabled" do
      config = render([message("user", "hi")],
        thinking: CrystalLLM::Thinking::Config.new(effort: "high", budget: 1024))["generationConfig"]

      config["thinkingConfig"].should eq(json(%({"includeThoughts": true, "thinkingLevel": "high",
        "thinkingBudget": 1024})))
    end

    # Addition: thinking that is not enabled sends no thinkingConfig.
    it "sends no thinkingConfig for thinking settings that ask for nothing" do
      config = render([message("user", "hi")], thinking: CrystalLLM::Thinking::Config.new)["generationConfig"]

      config.as_h.has_key?("thinkingConfig").should be_false
    end

    # Addition: an unfinished answer resumes through its continuation token.
    it "resumes an unfinished last answer through its continuation token" do
      unfinished = message("assistant", "Partial", continuation: JSON::Any.new("token-1"))

      payload = render([message("user", "Write a story"), unfinished])

      payload["continuationToken"].should eq("token-1")
      payload["contents"].should eq(json(%([{"role": "user", "parts": [{"text": "Write a story"}]}])))
    end

    # Addition: an explicit cache is attached by its name.
    it "attaches an explicit cache as cachedContent" do
      render([message("user", "hi")], caching: {"id" => JSON::Any.new("abc")})["cachedContent"]
        .should eq("cachedContents/abc")
      render([message("user", "hi")], caching: {"id" => JSON::Any.new("cachedContents/xyz")})["cachedContent"]
        .should eq("cachedContents/xyz")
      render([message("user", "hi")], caching: {} of String => JSON::Any).as_h.has_key?("cachedContent")
        .should be_false
    end

    # Addition: maybe_log_implicit_caching_note.
    it "notes implicit caching when caching is asked for without a cache" do
      note = "Gemini caches repeated prompt prefixes automatically"

      capture_log { render([message("user", "hi")], caching: {} of String => JSON::Any) }.should contain(note)
      capture_log { render([message("user", "hi").cache_until_here]) }.should contain(note)
      capture_log { render([message("user", "hi").cache_until_here], caching: false) }.should_not contain(note)
      capture_log { render([message("user", "hi")]) }.should_not contain(note)
      capture_log { render([message("user", "hi")], caching: {"id" => JSON::Any.new("abc")}) }.should_not contain(note)
    end
  end

  describe "#render_count_tokens_payload" do
    it "wraps the request in generateContentRequest without generationConfig" do
      model = GeminiSpec.model
      messages = [message("system", "Be terse."), message("user", "Hello")]

      payload = wire(protocol.render_count_tokens_payload(messages, tools: GeminiSpec.tools, model: model))

      request = payload["generateContentRequest"]
      request["model"].should eq("models/gemini-2.5-flash")
      request["contents"].should eq(json(%([{"role": "user", "parts": [{"text": "Hello"}]}])))
      request["systemInstruction"].should eq(json(%({"parts": [{"text": "Be terse."}]})))
      request.as_h.has_key?("generationConfig").should be_false
    end
  end

  describe "#parse_count_tokens_response" do
    it "reads totalTokens" do
      protocol.parse_count_tokens_response(GeminiSpec.response({totalTokens: 42})).should eq(42)
    end

    # Addition: the seam returns an Int64, so a body without a count raises.
    it "raises for a body without a count" do
      expect_raises(CrystalLLM::Error, "Gemini returned no token count") do
        protocol.parse_count_tokens_response(GeminiSpec.response({} of String => String))
      end
    end

    # Addition: count_tokens_url, through the provider.
    it "counts tokens at the model's countTokens endpoint" do
      GeminiSpec.with_server(FakeLLM.json({totalTokens: 7})) do |provider, requests|
        provider.count_tokens([message("user", "Hello")], model: GeminiSpec.model).should eq(7)

        requests.first.resource.should eq("/v1beta/models/gemini-2.5-flash:countTokens")
        JSON.parse(requests.first.body)["generateContentRequest"]["model"].should eq("models/gemini-2.5-flash")
      end
    end
  end

  describe "#render_messages" do
    it "leaves out an empty answer another provider signed" do
      messages = [
        message("user", "Question?"),
        message("assistant", nil, usage_entries: [usage("azure", "gpt-5.4")],
          thinking: CrystalLLM::Thinking.build(signature: "not-gemini")),
        message("user", "And now?"),
      ]

      result = protocol.messages_rendered(messages)

      wire(result).should eq(json(%([{"role": "user", "parts": [{"text": "Question?"}]},
        {"role": "user", "parts": [{"text": "And now?"}]}])))
    end

    it "leaves out an answer with empty text" do
      messages = [message("user", "Question?"), message("assistant", ""), message("user", "And now?")]

      result = protocol.messages_rendered(messages)

      wire(result).should eq(json(%([{"role": "user", "parts": [{"text": "Question?"}]},
        {"role": "user", "parts": [{"text": "And now?"}]}])))
    end

    it "keeps an empty question for the provider to refuse" do
      messages = [message("user", "Question?"), message("assistant", "Answer."), message("user", "")]

      result = protocol.messages_rendered(messages)

      wire(result.last).should eq(json(%({"role": "user", "parts": [{"text": ""}]})))
    end

    it "groups consecutive tool responses into a single user message with multiple function responses" do
      messages = [
        message("user", "Question?"),
        message("assistant", "", tool_calls: tool_calls(tool_call("call_1", "weather"),
          tool_call("call_2", "best_language_to_learn"))),
        message("tool", "Sunny", tool_call_id: "call_1"),
        message("tool", "Ruby", tool_call_id: "call_2"),
      ]

      result = protocol.messages_rendered(messages)

      result.size.should eq(3)
      tool_response = result.last
      tool_response["role"].should eq("user")
      tool_response["parts"].as_a.size.should eq(2)
      tool_response["parts"][0]["functionResponse"]["name"].should eq("weather")
      tool_response["parts"][1]["functionResponse"]["name"].should eq("best_language_to_learn")
    end

    it "restores call order when results of the same tool finish out of order" do
      messages = [
        message("user", "Question?"),
        message("assistant", "", tool_calls: tool_calls(tool_call("call_1", "weather", {city: "Berlin"}),
          tool_call("call_2", "weather", {city: "Paris"}))),
        message("tool", "Paris is sunny", tool_call_id: "call_2"),
        message("tool", "Berlin is rainy", tool_call_id: "call_1"),
      ]

      parts = protocol.messages_rendered(messages).last["parts"].as_a

      wire(parts.map(&.["functionResponse"]["response"]["content"])).should eq(
        json(%([[{"text": "Berlin is rainy"}], [{"text": "Paris is sunny"}]])))
    end

    it "signs the first unsigned call of each step in the current turn only" do
      calls = ->(ids : Array(String), signature : String?) do
        ids.to_h { |id| {id, tool_call(id, "lookup", thought_signature: signature)} }
      end
      messages = [
        message("user", "Question?"),
        message("assistant", "", tool_calls: calls.call(["a"], nil)),
        message("tool", "A", tool_call_id: "a"),
        message("assistant", "Answer."),
        message("user", "Again?"),
        message("assistant", "", tool_calls: calls.call(["b", "c"], nil)),
        message("tool", "B", tool_call_id: "b"),
        message("tool", "C", tool_call_id: "c"),
        message("assistant", "", tool_calls: calls.call(["d"], "sig")),
        message("tool", "D", tool_call_id: "d"),
      ]

      steps = protocol.messages_rendered(messages).select { |content| content["role"] == "model" }

      steps.map { |step| step["parts"].as_a.map(&.["thoughtSignature"]?.try(&.as_s)) }.should eq(
        [[nil], [nil], ["skip_thought_signature_validator", nil], ["sig"]])
    end

    it "does not send finish_reason back to the provider" do
      result = protocol.messages_rendered([message("assistant", "Done", finish_reason: "max_tokens")])

      result.first.as_h.has_key?("finishReason").should be_false
      result.first["parts"].should eq(json(%([{"text": "Done"}])))
    end

    # Addition: a model's own parts replay as they came, unsigned.
    it "replays the raw parts of an answer as Gemini returned them" do
      parts = json(%([{"executableCode": {"language": "PYTHON", "code": "print(4)"}},
        {"functionCall": {"name": "lookup", "args": {}}}]))
      answer = message("assistant", "", raw_content: parts, tool_calls: tool_calls(tool_call("a", "lookup")))

      result = protocol.messages_rendered([message("user", "Question?"), answer, message("tool", "A", tool_call_id: "a")])

      result[1].should eq(json(%({"role": "model", "parts": #{parts.to_json}})))
    end
  end

  describe "#warn_unsupported_citations" do
    it "warns when citations are asked of a model that does not support them" do
      log = capture_log { render(citations: true) }

      log.should match(/does not support citations/)
    end

    # Addition: no warning for a model the registry lists with citations.
    it "does not warn for a model that supports citations" do
      log = capture_log { render(model: GeminiSpec.model(capabilities: ["citations"]), citations: true) }

      log.should_not match(/does not support citations/)
    end
  end

  describe "#build_thinking_config" do
    it "keeps thoughts out of the response for display: :omitted" do
      thinking = CrystalLLM::Thinking::Config.new(effort: :high, display: :omitted)

      wire(protocol.build_thinking_config(GeminiSpec.model, thinking)).should eq(
        json(%({"includeThoughts": false, "thinkingLevel": "high"})))
    end

    it "raises for a display Gemini has no setting for" do
      thinking = CrystalLLM::Thinking::Config.new(effort: :high, display: :full)

      expect_raises(ArgumentError, /summarized or omitted/) do
        protocol.build_thinking_config(GeminiSpec.model, thinking)
      end
    end

    it "sends the effort level when one is set" do
      thinking = CrystalLLM::Thinking::Config.new(effort: :high)

      wire(protocol.build_thinking_config(GeminiSpec.model, thinking)).should eq(
        json(%({"includeThoughts": true, "thinkingLevel": "high"})))
    end

    it "sends a numeric budget when one is set" do
      thinking = CrystalLLM::Thinking::Config.new(budget: 1024)

      wire(protocol.build_thinking_config(GeminiSpec.model, thinking)).should eq(
        json(%({"includeThoughts": true, "thinkingBudget": 1024})))
    end

    it "turns thoughts off with a zero budget, which Vertex AI requires" do
      thinking = CrystalLLM::Thinking::Config.new(budget: 0)

      wire(protocol.build_thinking_config(GeminiSpec.model, thinking)).should eq(
        json(%({"includeThoughts": false, "thinkingBudget": 0})))
    end

    # Addition: the enabled flag alone.
    it "asks for a dynamic budget when thinking is turned on, and none when it is turned off" do
      on = CrystalLLM::Thinking::Config.new(enabled: true)
      off = CrystalLLM::Thinking::Config.new(enabled: false)

      wire(protocol.build_thinking_config(GeminiSpec.model, on)).should eq(
        json(%({"includeThoughts": true, "thinkingBudget": -1})))
      wire(protocol.build_thinking_config(GeminiSpec.model, off)).should eq(
        json(%({"includeThoughts": false, "thinkingBudget": 0})))
    end
  end

  describe "#render_role" do
    it "maps assistant to model and the rest to user" do
      protocol.render_role("assistant").should eq("model")
      protocol.render_role("system").should eq("user")
      protocol.render_role("tool").should eq("user")
      protocol.render_role("user").should eq("user")
    end
  end

  describe "#render_system_instruction" do
    it "skips empty system messages" do
      protocol.system_instruction([message("system", "")]).should be_nil
    end
  end

  describe "replaying an answer" do
    data_fields = %w[text inline_data file_data functionCall functionResponse]

    answer = ->(content : String?, thinking : CrystalLLM::Thinking?) do
      message("assistant", content, thinking: thinking, usage_entries: [usage])
    end

    replay = ->(msg : CrystalLLM::Message) { wire(protocol.render_parts(msg)) }

    it "sends a signature without thinking text back on the answer part" do
      parts = replay.call(answer.call("Done.", CrystalLLM::Thinking.build(text: nil, signature: "sig")))

      parts.as_a.all? { |part| part.as_h.keys.any? { |key| data_fields.includes?(key) } }.should be_true
      parts.should eq(json(%([{"text": "Done.", "thoughtSignature": "sig"}])))
    end

    it "keeps the thought summary unsigned ahead of the signed answer" do
      parts = replay.call(answer.call("Done.", CrystalLLM::Thinking.build(text: "Adding.", signature: "sig")))

      parts.should eq(json(%([{"thought": true, "text": "Adding."}, {"text": "Done.", "thoughtSignature": "sig"}])))
    end

    it "carries the signature of an answer without content in an empty text part" do
      parts = replay.call(answer.call(nil, CrystalLLM::Thinking.build(signature: "sig")))

      parts.should eq(json(%([{"text": "", "thoughtSignature": "sig"}])))
    end

    it "sends an answer back with its parts as Gemini returned them" do
      parts = json(%([{"text": "Adding.", "thought": true}, {"text": "5 + 3 = 8", "thoughtSignature": "sig"}]))
      parsed = protocol.parse_completion_body(json(%({"candidates": [{"content": {"parts": #{parts.to_json}}}]})),
        raw: nil).not_nil!

      replayed = replay.call(answer.call(parsed.content, parsed.thinking))

      replayed.should eq(parts)
    end
  end

  describe "#parse_citations" do
    it "returns nothing without grounding metadata" do
      protocol.citations(json("{}"), json(%([{"text": "text"}])).as_a).should eq([] of CrystalLLM::Citation)
    end

    it "cites every grounding chunk when there are no supports" do
      data = json(<<-JSON)
        {"candidates": [{"groundingMetadata": {"groundingChunks": [
          {"web": {"uri": "https://a.example", "title": "A"}},
          {"retrievedContext": {"uri": "https://b.example", "title": "B"}},
          {"unknown": {}},
          "not a chunk"
        ]}}]}
        JSON

      citations = protocol.citations(data, json(%([{"text": "text"}])).as_a)

      citations.map(&.url).should eq(["https://a.example", "https://b.example"])
      citations.map(&.source_index).should eq([0, 1])
    end

    it "anchors supports to character offsets in the response text" do
      data = json(%({"candidates": [{"groundingMetadata": {
        "groundingChunks": [{"web": {"uri": "https://a.example", "title": "A"}}],
        "groundingSupports": [{"segment": {"endIndex": #{"Café".bytesize}, "text": "Café"},
          "groundingChunkIndices": [0, 9]}]}}]}))

      citations = protocol.citations(data, json(%([{"text": "Café is French"}])).as_a)

      citations.size.should eq(1)
      citations.first.start_index.should eq(0)
      citations.first.end_index.should eq(4)
    end

    it "anchors a citation to its own part after Unicode, thinking and media parts" do
      parts = json(%([{"text": "hidden", "thought": true}, {"inlineData": {}},
        {"text": "前言。Ruby"}, {"text": "甲😀Ruby"}]))
      data = json(%({"candidates": [{
        "content": {"parts": #{parts.to_json}},
        "groundingMetadata": {
          "groundingChunks": [{"web": {"uri": "https://ruby-lang.org"}}],
          "groundingSupports": [{
            "segment": {"partIndex": 3, "startIndex": #{"甲😀".bytesize}, "endIndex": #{"甲😀Ruby".bytesize},
              "text": "Ruby"},
            "groundingChunkIndices": [0]}]}}]}))

      citation = protocol.citations(data, parts.as_a).first

      {citation.start_index, citation.end_index}.should eq({9, 13})
      start_index = citation.start_index.not_nil!
      "前言。Ruby甲😀Ruby"[start_index...citation.end_index.not_nil!].should eq(citation.text)
    end

    [-1, 1, 3].each do |part_index|
      it "leaves offsets unset when part #{part_index} is outside the response" do
        data = json(%({"candidates": [{
          "content": {"parts": [{"text": "Ruby"}]},
          "groundingMetadata": {
            "groundingChunks": [{"web": {"uri": "https://ruby-lang.org"}}],
            "groundingSupports": [{"segment": {"partIndex": #{part_index}, "endIndex": 4},
              "groundingChunkIndices": [0]}]}}]}))

        citation = protocol.citations(data, data["candidates"][0]["content"]["parts"].as_a).first

        citation.url.should eq("https://ruby-lang.org")
        citation.start_index.should be_nil
        citation.end_index.should be_nil
      end
    end

    it "preserves a reported empty span at the end of a part" do
      parts = json(%([{"text": "Ruby"}])).as_a
      data = json(%({"candidates": [{"groundingMetadata": {
        "groundingChunks": [{"web": {"uri": "https://ruby-lang.org"}}],
        "groundingSupports": [{"segment": {"startIndex": 4, "endIndex": 4, "text": ""},
          "groundingChunkIndices": [0]}]}}]}))

      citation = protocol.citations(data, parts).first

      {citation.start_index, citation.end_index}.should eq({4, 4})
      "Ruby"[citation.start_index.not_nil!...citation.end_index.not_nil!].should eq("")
    end

    [{0, -1}, {0, 6}, {0, 4}, {5, 0}].each do |(start_index, end_index)|
      it "keeps the source without a span for invalid byte range #{start_index}...#{end_index}" do
        parts = json(%([{"text": "Café"}])).as_a
        data = json(%({"candidates": [{"groundingMetadata": {
          "groundingChunks": [{"web": {"uri": "https://ruby-lang.org"}}],
          "groundingSupports": [{"segment": {"startIndex": #{start_index}, "endIndex": #{end_index}},
            "groundingChunkIndices": [0]}]}}]}))

        citation = protocol.citations(data, parts).first

        citation.url.should eq("https://ruby-lang.org")
        citation.start_index.should be_nil
        citation.end_index.should be_nil
      end
    end

    [%({"text": "hidden", "thought": true}), %({"inlineData": {}})].each do |part|
      it "leaves offsets unset when the cited part contains #{json(part).as_h.keys.join(", ")}" do
        data = json(%({"candidates": [{"groundingMetadata": {
          "groundingChunks": [{"web": {"uri": "https://ruby-lang.org"}}],
          "groundingSupports": [{"segment": {"partIndex": 0, "endIndex": 4}, "groundingChunkIndices": [0]}]}}]}))

        citation = protocol.citations(data, [json(part), json(%({"text": "Ruby"}))]).first

        citation.start_index.should be_nil
        citation.end_index.should be_nil
      end
    end

    it "measures a segment without a part across the visible text after thinking" do
      parts = json(%([{"text": "hidden", "thought": true}, {"text": "前言。"}, {"text": "Ruby"}])).as_a
      data = json(%({"candidates": [{"groundingMetadata": {
        "groundingChunks": [{"web": {"uri": "https://ruby-lang.org"}}],
        "groundingSupports": [{"segment": {"startIndex": #{"前言。".bytesize}, "endIndex": #{"前言。Ruby".bytesize},
          "text": "Ruby"}, "groundingChunkIndices": [0]}]}}]}))

      citation = protocol.citations(data, parts).first

      {citation.start_index, citation.end_index}.should eq({3, 7})
    end

    it "leaves offsets nil when the support carries no segment" do
      data = json(%({"candidates": [{"groundingMetadata": {
        "groundingChunks": [{"web": {"uri": "https://a.example"}}],
        "groundingSupports": [{"groundingChunkIndices": [0]}]}}]}))

      citation = protocol.citations(data, json(%([{"text": "text"}])).as_a).first

      citation.start_index.should be_nil
      citation.end_index.should be_nil
    end
  end

  describe "#parse_content" do
    it "returns empty content for a response with no candidate" do
      protocol.content(json("{}")).should eq({"", [] of CrystalLLM::Attachment})
    end

    it "returns empty content for a candidate with no parts" do
      protocol.content(json(%({"candidates": [{"content": {}}]}))).should eq({"", [] of CrystalLLM::Attachment})
    end
  end

  describe "#parse_thought_signature" do
    it "reads the signature off a function call part" do
      protocol.thought_signature(json(%([{"functionCall": {"thought_signature": "sig"}}])).as_a).should eq("sig")
    end

    it "returns nil when no part carries one" do
      protocol.thought_signature(json(%([{"text": "hi"}])).as_a).should be_nil
    end
  end

  describe "#parse_completion_response" do
    it "counts each distinct web search query the grounding ran" do
      message = parse(%({"candidates": [{
        "content": {"parts": [{"text": "Ruby 4.0.7"}]},
        "groundingMetadata": {"webSearchQueries": ["ruby 4.0.7 released", "ruby releases", "", "ruby releases"]}}],
        "usageMetadata": {"promptTokenCount": 534, "candidatesTokenCount": 313}}))

      message.tokens.server_tool_use.should eq({"web_search_requests" => 2})
    end

    it "puts the search suggestions on the live search call only" do
      suggestions = %(<style>.container { display: flex; }</style><div class="container">Ruby 4.0.7</div>)
      message = parse(%({"candidates": [{
        "content": {"parts": [{"text": "Ruby 4.0.7"}]},
        "groundingMetadata": {"searchEntryPoint": {"renderedContent": #{suggestions.to_json}},
          "webSearchQueries": ["ruby 4.0.7 released"]}}],
        "usageMetadata": {}}))
      search = message.server_tool_calls.find! { |call| call.type == "google_search" }

      search.search_suggestions.should eq(suggestions)
      search.to_h.to_json.should_not contain("container")
    end

    it "drops search suggestions from the parts it keeps for replay" do
      parts = json(%([
        {"thoughtSignature": "sig-1",
          "toolCall": {"toolType": "GOOGLE_SEARCH_WEB", "id": "call_1",
            "args": {"queries": ["latest stable ruby version"]}}},
        {"thoughtSignature": "sig-2",
          "toolResponse": {"toolType": "GOOGLE_SEARCH_WEB", "id": "call_1",
            "response": {"search_suggestions": "<style></style>"}}},
        {"executableCode": {"language": "PYTHON", "code": "print(4)"}},
        {"codeExecutionResult": {"outcome": "OUTCOME_OK", "output": "4\\n"}},
        {"text": "Ruby 4.0.7 is the latest."}
      ]))

      message = parse(%({"candidates": [{"content": {"parts": #{parts.to_json}}}], "usageMetadata": {}}))

      raw_content = message.raw_content.not_nil!
      raw_content[1].should eq(json(%({"thoughtSignature": "sig-2",
        "toolResponse": {"toolType": "GOOGLE_SEARCH_WEB", "id": "call_1", "response": {}}})))
      {0, 2, 3, 4}.map { |index| raw_content[index] }.should eq({0, 2, 3, 4}.map { |index| parts[index] })
    end

    it "counts no web searches without grounding" do
      message = parse(%({"candidates": [{"content": {"parts": [{"text": "Hi"}]}}],
        "usageMetadata": {"promptTokenCount": 3, "candidatesTokenCount": 1}}))

      message.tokens.server_tool_use.should be_nil
    end

    it "leaves output tokens unknown when the response reports no usage" do
      message = parse(%({"candidates": [{"content": {"parts": [{"text": "Hi"}]}}]}))

      message.tokens.output.should be_nil
    end

    it "adds thinking tokens to the reported output tokens" do
      message = parse(%({"candidates": [{"content": {"parts": [{"text": "Hi"}]}}],
        "usageMetadata": {"candidatesTokenCount": 0, "thoughtsTokenCount": 4}}))

      message.tokens.output.should eq(4)
    end

    it "normalizes finishReason" do
      message = parse(%({"candidates": [{"finishReason": "SAFETY", "content": {"parts": [{"text": "No"}]}}]}))

      message.finish_reason.should eq("content_filter")
    end

    it "turns an unmapped finish reason into a lowercase Symbol" do
      %w[OTHER MALFORMED_FUNCTION_CALL].map { |reason| protocol.normalize_finish_reason(reason) }
        .should eq(%w[other malformed_function_call])
    end

    it "keeps thought-only parts out of assistant content" do
      message = parse(%({"candidates": [{"content": {"parts": [{"thought": true, "text": "Internal reasoning only"}]}}],
        "usageMetadata": {}}))

      message.content.should eq("")
      message.thinking.try(&.text).should eq("Internal reasoning only")
    end

    it "keeps non-thought text in content when mixed with thought parts" do
      message = parse(%({"candidates": [{"content": {"parts": [
        {"thought": true, "text": "Reasoning trace"}, {"text": "{\\"ok\\":true}"}]}}], "usageMetadata": {}}))

      message.content.should eq(%({"ok":true}))
      message.thinking.try(&.text).should eq("Reasoning trace")
    end

    it "captures cached token usage when present" do
      message = parse(%({"candidates": [{"content": {"parts": [{"text": "Hi"}]}}],
        "usageMetadata": {"promptTokenCount": 42, "candidatesTokenCount": 8, "cachedContentTokenCount": 21}}))

      message.tokens.input.should eq(21)
      message.tokens.output.should eq(8)
      message.tokens.cache_read.should eq(21)
    end

    it "bills the tool-use prompt as input" do
      message = parse(%({"candidates": [{"content": {"parts": [{"text": "Done"}]}}],
        "usageMetadata": {"promptTokenCount": 88, "candidatesTokenCount": 131, "toolUsePromptTokenCount": 155,
          "thoughtsTokenCount": 226, "cachedContentTokenCount": 40, "totalTokenCount": 600}}))

      tokens = message.tokens
      {tokens.input, tokens.cache_read, tokens.output, tokens.thinking}.should eq({203, 40, 357, 226})
    end

    it "reports no uncached input when the cache covers the prompt and the tool-use prompt" do
      message = parse(%({"candidates": [{"content": {"parts": [{"text": "Done"}]}}],
        "usageMetadata": {"promptTokenCount": 30, "toolUsePromptTokenCount": 12, "cachedContentTokenCount": 42}}))

      {message.tokens.input, message.tokens.cache_read}.should eq({0, 42})
    end

    # Carried over from the 1.16 Crystal spec.
    it "reads the content, the model version and the token counts" do
      message = parse(%({"candidates": [{"content": {"parts": [{"text": "Hello there!"}], "role": "model"}}],
        "modelVersion": "gemini-2.0-flash", "usageMetadata": {"promptTokenCount": 12, "candidatesTokenCount": 5}}))

      message.role.should eq("assistant")
      message.content.should eq("Hello there!")
      message.model_id.should eq("gemini-2.0-flash")
      message.tokens.input.should eq(12)
      message.tokens.output.should eq(5)
      message.tool_call?.should be_false
    end

    # Addition: without a model version the message names the request's model.
    it "falls back to the request's model without a model version" do
      parse(%({"candidates": [{"content": {"parts": [{"text": "Hi"}]}}]})).model_id.should eq("gemini-2.5-flash")
    end

    # Carried over from the 1.16 Crystal spec.
    it "parses function-call parts into tool calls, with empty content" do
      message = parse(%({"candidates": [{"content": {"parts": [
        {"functionCall": {"name": "get_weather", "args": {"city": "Paris"}}}]}}],
        "usageMetadata": {"promptTokenCount": 10, "candidatesTokenCount": 8}}))

      message.tool_call?.should be_true
      message.tool_calls.size.should eq(1)
      message.tool_calls.first.name.should eq("get_weather")
      message.tool_calls.first.arguments["city"].should eq("Paris")
      message.content.should eq("")
    end

    # Carried over from the 1.16 Crystal spec.
    it "joins the thought parts into thinking with the first signature" do
      message = parse(%({"candidates": [{"content": {"parts": [
        {"thought": true, "text": "Reasoning ", "thoughtSignature": "g-sig"},
        {"thought": true, "text": "more."},
        {"text": "Final answer."}]}}],
        "usageMetadata": {"promptTokenCount": 10, "candidatesTokenCount": 5, "thoughtsTokenCount": 7}}))

      message.content.should eq("Final answer.")
      thinking = message.thinking.should_not be_nil
      thinking.text.should eq("Reasoning more.")
      thinking.signature.should eq("g-sig")
      message.tokens.thinking.should eq(7)
      message.tokens.output.should eq(12)
    end

    # Addition: a blocked prompt reports its block reason.
    it "normalizes a prompt's block reason" do
      parse(%({"promptFeedback": {"blockReason": "PROHIBITED_CONTENT"}})).finish_reason.should eq("content_filter")
    end

    # Addition: parse_continuation.
    it "keeps the continuation token and the parts of an unfinished answer" do
      message = parse(%({"candidates": [{"content": {"parts": [{"text": "Once upon"}]},
        "finishReason": "CONTINUATION", "continuationToken": "token-1"}]}))

      message.continuation.should eq("token-1")
      message.finish_reason.should be_nil
      message.raw_content.should eq(json(%([{"text": "Once upon"}])))
    end

    # Addition: parse_continuation.
    it "ignores a continuation token on a finished answer" do
      message = parse(%({"candidates": [{"content": {"parts": [{"text": "Once upon"}]},
        "finishReason": "MAX_TOKENS", "continuationToken": "token-1"}]}))

      message.continuation.should be_nil
      message.finish_reason.should eq("max_tokens")
      message.raw_content.should be_nil
    end

    # Addition: parse_server_tool_calls for code execution.
    it "reads code execution parts as server tool calls" do
      message = parse(%({"candidates": [{"content": {"parts": [
        {"executableCode": {"language": "PYTHON", "code": "print(4)"}},
        {"codeExecutionResult": {"outcome": "OUTCOME_OK", "output": "4"}},
        {"text": "4"}]}}]}))

      calls = message.server_tool_calls
      calls.map(&.type).should eq(%w[executable_code code_execution_result])
      calls[0].input.should eq(json(%({"language": "PYTHON", "code": "print(4)"})))
      calls[0].result.should be_nil
      calls[1].result.should eq(json(%({"outcome": "OUTCOME_OK", "output": "4"})))
      message.content.should eq("4")
    end

    # Addition: metadata_server_tool_calls and web_grounding_chunks.
    it "reads searches with their web pages, and URL fetches, as server tool calls" do
      message = parse(%({"candidates": [{"content": {"parts": [{"text": "Ruby"}]},
        "groundingMetadata": {"webSearchQueries": ["ruby"],
          "groundingChunks": [{"web": {"uri": "https://a.example"}}, {"retrievedContext": {"uri": "doc"}}]},
        "urlContextMetadata": {"urlMetadata": [{"retrievedUrl": "https://b.example"}]}}]}))

      search, fetch = message.server_tool_calls
      search.type.should eq("google_search")
      search.input.should eq(json(%({"queries": ["ruby"]})))
      search.result.should eq(json(%([{"web": {"uri": "https://a.example"}}])))
      search.raw.should eq(json(%({"webSearchQueries": ["ruby"]})))
      search.search_suggestions.should be_nil
      fetch.type.should eq("url_context")
      fetch.result.should eq(json(%({"urlMetadata": [{"retrievedUrl": "https://b.example"}]})))
    end

    # Addition: web_grounding_chunks without web pages.
    it "leaves a search without web pages without a result" do
      message = parse(%({"candidates": [{"content": {"parts": [{"text": "Ruby"}]},
        "groundingMetadata": {"webSearchQueries": ["ruby"], "groundingChunks": [{"retrievedContext": {"uri": "doc"}}]}}]}))

      message.server_tool_calls.first.result.should be_nil
    end
  end

  describe "agentic video" do
    parts = %([
      {"thought": true, "text": "Reading the transcript first."},
      {"thoughtSignature": "sig_A", "toolCall": {"id": "call_1"}},
      {"thoughtSignature": "sig_B", "toolResponse": {"id": "call_1"}},
      {"text": "Waves roll onto a beach.", "thoughtSignature": "sig_E"}
    ])
    body = %({"candidates": [{"content": {"role": "model", "parts": #{parts}}, "finishReason": "STOP"}],
      "usageMetadata": {"promptTokenCount": 300, "candidatesTokenCount": 9, "toolUsePromptTokenCount": 1200}})

    it "answers with the text and bills what the navigation loaded as input" do
      message = parse(body)

      message.content.should eq("Waves roll onto a beach.")
      message.tokens.input.should eq(1500)
    end

    # Ported at the provider level: upstream renders the request of a chat.
    it "replays the answer under its own signature, without the navigation steps Gemini refuses back" do
      model = GeminiSpec.model("gemini-3.8-flash")
      answer = CrystalLLM::Message.new(parse(body).to_h)
      answer.crystal_llm_usage_entries = [usage("gemini", "gemini-3.8-flash")]
      messages = [message("user", "What happens in this video?"), answer, message("user", "And then?")]

      contents = wire(GeminiSpec.provider.render(messages, tools: GeminiSpec.tools, temperature: nil, model: model))["contents"]

      contents[1]["parts"].should eq(json(%([{"thought": true, "text": "Reading the transcript first."},
        {"text": "Waves roll onto a beach.", "thoughtSignature": "sig_E"}])))
    end
  end

  # Additions: the seams and hooks no upstream example reaches.
  describe "through the provider" do
    it "posts to the model's generateContent endpoint and parses the answer" do
      reply = FakeLLM.json({candidates:   [{content: {parts: [{text: "Hello"}]}, finishReason: "STOP"}],
                            modelVersion: "gemini-2.5-flash-001"})
      GeminiSpec.with_server(reply) do |provider, requests|
        message = provider.complete([message("user", "Hi")], tools: GeminiSpec.tools, temperature: 0.5,
          model: GeminiSpec.model)

        requests.first.resource.should eq("/v1beta/models/gemini-2.5-flash:generateContent")
        JSON.parse(requests.first.body)["contents"].should eq(json(%([{"role": "user", "parts": [{"text": "Hi"}]}])))
        message.content.should eq("Hello")
        message.model_id.should eq("gemini-2.5-flash-001")
        message.finish_reason.should eq("stop")
      end
    end

    it "names the request's model in completion_url and count_tokens_url" do
      protocol.completion_url.should eq("models/gemini-2.5-flash:generateContent")
      protocol.count_tokens_url.should eq("models/gemini-2.5-flash:countTokens")
    end

    it "maps every finish reason Gemini documents" do
      protocol.finish_reasons.should eq(CrystalLLM::Protocols::Gemini::Chat::FINISH_REASONS)
      protocol.normalize_finish_reason("STOP").should eq("stop")
      protocol.normalize_finish_reason("IMAGE_SAFETY").should eq("content_filter")
      protocol.normalize_finish_reason("CONTINUATION").should be_nil
      protocol.normalize_finish_reason(nil).should be_nil
    end

    it "uploads large files to the Files API, at the threshold of Gemini or Vertex AI" do
      protocol.file_references?.should be_true
      protocol.upload_threshold.should eq(20 * 1024 * 1024)
      protocol(provider: VertexAI.new(GeminiSpec.config)).upload_threshold.should eq(7 * 1024 * 1024)
    end

    it "takes images, video, audio, PDFs and text as files" do
      fixtures = File.join(__DIR__, "../../fixtures")
      %w[ruby.png sample.pdf ruby.txt].each do |name|
        protocol.file_attachable?(CrystalLLM::Attachment.new(File.join(fixtures, name))).should be_true
      end
      archive = CrystalLLM::Attachment.new(IO::Memory.new("PK"), filename: "archive.zip")
      protocol.file_attachable?(archive).should be_false
    end
  end
end

# Additions: the class-level helpers of protocols/gemini.rb.
describe CrystalLLM::Protocols::Gemini do
  it "reads the search results of a message as web sources" do
    message = CrystalLLM::Protocols::Gemini.new(GeminiSpec.provider, GeminiSpec.model)
      .parse_completion_body(json(%({"candidates": [{"content": {"parts": [{"text": "Ruby"}]},
        "groundingMetadata": {"webSearchQueries": ["ruby"], "groundingChunks": [
          {"web": {"uri": "https://vertexaisearch.cloud.google.com/grounding-api-redirect/abc", "title": "ruby-lang.org"}},
          {"web": {"uri": "https://ruby-lang.org/en/", "title": "Read with url_context"}}]}}]})), raw: nil).not_nil!

    sources = CrystalLLM::Protocols::Gemini.parse_web_sources(message)

    sources.map(&.url).should eq(["https://vertexaisearch.cloud.google.com/grounding-api-redirect/abc"])
    sources.map(&.title).should eq(["ruby-lang.org"])
  end

  it "places the options of each server tool alias inside its tool key" do
    aliases = CrystalLLM::Protocols::Gemini.new(GeminiSpec.provider, GeminiSpec.model).server_tool_aliases.not_nil!
    options = {"max_uses" => JSON::Any.new(2_i64)}

    aliases.keys.sort.should eq(%w[code_execution file_search google_maps google_search url_context web_fetch web_search])
    wire(aliases["web_search"].as(Proc(Hash(String, JSON::Any), Hash(String, JSON::Any))).call(options)).should eq(json(%({"tool": {"google_search": {"max_uses": 2}}})))
    wire(aliases["web_fetch"].as(Proc(Hash(String, JSON::Any), Hash(String, JSON::Any))).call(options)).should eq(json(%({"tool": {"url_context": {"max_uses": 2}}})))
    wire(aliases["code_execution"].as(Proc(Hash(String, JSON::Any), Hash(String, JSON::Any))).call(options)).should eq(json(%({"tool": {"code_execution": {"max_uses": 2}}})))
  end
end
