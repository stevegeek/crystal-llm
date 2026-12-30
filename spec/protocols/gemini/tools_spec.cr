# ported from spec/ruby_llm/protocols/gemini/tools_spec.rb @ ruby_llm 2.3.0.

require "../../spec_helper"
require "../../support/gemini_provider"

# Reads the private tool helpers.
private class ToolsSpecProtocol < CrystalLLM::Protocols::Gemini
  def tool_config(tool_choice : String) : Hash(String, JSON::Any)
    build_tool_config(JSON::Any.new(tool_choice))
  end

  def multimodal?(model : CrystalLLM::Model | String | Nil) : Bool
    multimodal_function_responses_supported?(model)
  end

  def declaration(tool : CrystalLLM::Tool) : Hash(String, JSON::Any)
    function_declaration_for(tool)
  end
end

# A tool whose schema comes from its declared parameters.
private class CityLookup < CrystalLLM::Tool
  description "Looks up a city"
  parameter :city, description: "City name"

  def execute(city : String)
    city
  end
end

private def protocol(model_id : String? = nil) : ToolsSpecProtocol
  ToolsSpecProtocol.new(GeminiSpec.provider, model_id.try { |id| GeminiSpec.model(id) })
end

private def json(text : String) : JSON::Any
  JSON.parse(text)
end

# What a rendered value is on the wire.
private def wire(value) : JSON::Any
  JSON.parse(value.to_json)
end

private def tool_call(id : String, name : String, arguments = {} of String => JSON::Any) : CrystalLLM::ToolCall
  CrystalLLM::ToolCall.new(id: id, name: name, arguments: CrystalLLM::Support::JSONValue.any(arguments).as_h)
end

private def tool_calls(*calls : CrystalLLM::ToolCall) : Hash(String, CrystalLLM::ToolCall)
  calls.to_h { |call| {call.id.not_nil!, call} }
end

private def fixture(name : String) : String
  File.join(__DIR__, "../../fixtures", name)
end

private def format_for(model_id : String, attachment : CrystalLLM::Attachment) : JSON::Any
  message = CrystalLLM::Message.new(role: "tool", content: "Found it", attachments: [attachment],
    tool_call_id: "uuid-123")
  wire(protocol(model_id).render_tool_result(message))
end

private def declared(schema : String) : JSON::Any
  tool = GeminiSpec::Tool.new("lookup", "Looks up", json(schema).as_h)
  wire(protocol.render_tools(GeminiSpec.tools(tool)))[0]["functionDeclarations"][0]
end

describe CrystalLLM::Protocols::Gemini::Tools do
  describe "#parse_tool_calls" do
    it "captures all function calls returned in a single candidate" do
      data = json(%({"candidates": [{"content": {"parts": [
        {"functionCall": {"name": "weather", "args": {"latitude": "52.5200", "longitude": "13.4050"}}},
        {"functionCall": {"name": "best_language_to_learn", "args": {}}}]}}]}))

      tool_calls = protocol.parse_tool_calls(data).not_nil!

      tool_calls.size.should eq(2)
      tool_calls.values.map(&.name).should eq(%w[weather best_language_to_learn])
      tool_calls.values.first.arguments.should eq(json(%({"latitude": "52.5200", "longitude": "13.4050"})).as_h)
      tool_calls.values.last.arguments.should be_empty
    end

    # Addition: the id is generated, and the signature is read from either spelling.
    it "gives each call an id of its own and reads its signature" do
      data = json(%({"candidates": [{"content": {"parts": [
        {"text": "Checking"},
        {"functionCall": {"name": "weather"}, "thoughtSignature": "sig-a"},
        {"functionCall": {"name": "local_time", "args": null}, "thought_signature": "sig-b"},
        {"functionCall": {"name": "ping", "args": {}}}]}}]}))

      tool_calls = protocol.parse_tool_calls(data).not_nil!

      tool_calls.keys.uniq.size.should eq(3)
      tool_calls.each { |id, call| call.id.should eq(id) }
      tool_calls.values.map(&.thought_signature).should eq(["sig-a", "sig-b", nil])
      tool_calls.values.map(&.arguments.empty?).should eq([true, true, true])
    end
  end

  describe "#render_tool_call" do
    it "keeps the attachments of a tool call message with no text" do
      image = CrystalLLM::Attachment.new(IO::Memory.new(Bytes[0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]),
        filename: "a.png")
      message = CrystalLLM::Message.new(role: "assistant", content: nil, attachments: [image],
        tool_calls: tool_calls(tool_call("a", "weather")))

      protocol.render_tool_call(message).map(&.keys).should eq([["inline_data"], ["functionCall"]])
    end

    it "sends no text part for empty content" do
      message = CrystalLLM::Message.new(role: "assistant", content: "",
        tool_calls: tool_calls(tool_call("a", "weather")))

      protocol.render_tool_call(message).map(&.keys).should eq([["functionCall"]])
    end

    it "outputs a functionCall part for each tool call and preserves assistant text" do
      message = CrystalLLM::Message.new(role: "assistant", content: "Working on it...",
        tool_calls: tool_calls(tool_call("a", "weather", {latitude: "52.5200"}),
          tool_call("b", "best_language_to_learn")))

      result = protocol.render_tool_call(message)

      result.size.should eq(3)
      wire(result[0]).should eq(json(%({"text": "Working on it..."})))
      result[1]["functionCall"].should eq(json(%({"name": "weather", "args": {"latitude": "52.5200"}})))
      result[2]["functionCall"].should eq(json(%({"name": "best_language_to_learn", "args": {}})))
    end

    it "sends parallel calls back in order with only the first one signed, as Gemini returned them" do
      parts = json(%([
        {"functionCall": {"name": "weather", "args": {"city": "Zurich"}}, "thoughtSignature": "sig"},
        {"functionCall": {"name": "local_time", "args": {"city": "Zurich"}}},
        {"functionCall": {"name": "weather", "args": {"city": "Paris"}}},
        {"functionCall": {"name": "local_time", "args": {"city": "Paris"}}}]))
      message = protocol.parse_completion_body(
        CrystalLLM::Support::JSONValue.any({candidates: [{content: {parts: parts}}]}), raw: nil).not_nil!

      wire(protocol.render_tool_call(message)).should eq(parts)
    end
  end

  describe "#render_tool_result" do
    it "uses the tool call id for Gemini function responses" do
      message = CrystalLLM::Message.new(role: "tool", content: "Result payload", tool_call_id: "uuid-123")

      wire(protocol.render_tool_result(message)).should eq(json(%([{"functionResponse": {
        "name": "uuid-123", "response": {"name": "uuid-123", "content": [{"text": "Result payload"}]}}}])))
    end

    it "uses a placeholder when the tool returns no content" do
      message = CrystalLLM::Message.new(role: "tool", content: "", tool_call_id: "uuid-123")

      wire(protocol.render_tool_result(message)).should eq(json(%([{"functionResponse": {
        "name": "uuid-123", "response": {"name": "uuid-123", "content": [{"text": "(no output)"}]}}}])))
    end

    # Addition: the formatter passes the name of the function that was called.
    it "names the function when it is given one" do
      message = CrystalLLM::Message.new(role: "tool", content: nil, tool_call_id: "uuid-123")

      wire(protocol.render_tool_result(message, "weather")).should eq(json(%([{"functionResponse": {
        "name": "weather", "response": {"name": "weather", "content": [{"text": "(no output)"}]}}}])))
    end

    context "with attachments" do
      it "nests media inside functionResponse.parts for Gemini 3 models" do
        result = format_for("gemini-3-flash-preview", CrystalLLM::Attachment.new(fixture("ruby.png")))

        result.as_a.size.should eq(1)
        media_parts = result[0]["functionResponse"]["parts"].as_a
        media_parts.size.should eq(1)
        media_parts.first["inline_data"]["mime_type"].should eq("image/png")
      end

      it "keeps media as sibling parts for models before Gemini 3" do
        result = format_for("gemini-2.5-flash", CrystalLLM::Attachment.new(fixture("ruby.png")))

        result[0]["functionResponse"].as_h.has_key?("parts").should be_false
        result.as_a.last.as_h.has_key?("inline_data").should be_true
      end

      it "nests media for the latest aliases, which track the newest release" do
        %w[gemini-flash-latest gemini-pro-latest gemini-flash-lite-latest].each do |id|
          result = format_for(id, CrystalLLM::Attachment.new(fixture("ruby.png")))

          result.as_a.size.should eq(1)
          result[0]["functionResponse"]["parts"][0]["inline_data"]["mime_type"].should eq("image/png")
        end
      end

      it "folds text files into the function response, since Vertex refuses sibling text parts" do
        text = fixture("ruby.txt")

        %w[gemini-3-flash-preview gemini-2.5-flash].each do |id|
          result = format_for(id, CrystalLLM::Attachment.new(text))

          result.as_a.size.should eq(1)
          result[0]["functionResponse"].as_h.has_key?("parts").should be_false
          result[0]["functionResponse"]["response"]["content"].should eq(
            wire([{text: "Found it"}, {text: CrystalLLM::Attachment.new(text).for_llm}]))
        end
      end

      it "keeps provider-managed files as sibling parts on Gemini 3 models" do
        uploaded = CrystalLLM::UploadedFile.new(id: "files/abc123", provider: "gemini", filename: "ruby.png",
          byte_size: 1234, mime_type: "image/png")

        result = format_for("gemini-3-flash-preview", CrystalLLM::Attachment.new(uploaded))

        result[0]["functionResponse"].as_h.has_key?("parts").should be_false
        result.as_a.last.as_h.has_key?("file_data").should be_true
      end

      # Addition: a result that is only files has no text in its response.
      it "sends no placeholder for a result that is only a file" do
        message = CrystalLLM::Message.new(role: "tool", content: nil, tool_call_id: "uuid-123",
          attachments: [CrystalLLM::Attachment.new(fixture("ruby.png"))])

        result = wire(protocol("gemini-3-flash-preview").render_tool_result(message))

        result[0]["functionResponse"]["response"]["content"].as_a.should be_empty
        result[0]["functionResponse"]["parts"].as_a.size.should eq(1)
      end

      # Addition: a provider-managed text file is a reference, not text.
      it "keeps a provider-managed text file beside the function response" do
        uploaded = CrystalLLM::UploadedFile.new(id: "files/notes", provider: "gemini", filename: "notes.txt",
          mime_type: "text/plain")

        result = format_for("gemini-2.5-flash", CrystalLLM::Attachment.new(uploaded))

        result[0]["functionResponse"]["response"]["content"].should eq(wire([{text: "Found it"}]))
        result[1].should eq(wire({file_data: {mime_type: "text/plain", file_uri: "files/notes"}}))
      end
    end
  end

  describe "#render_tools" do
    it "sends nothing when there are no tools" do
      protocol.render_tools(GeminiSpec.tools).should be_empty
    end

    it "declares a tool with no parameters" do
      tool = GeminiSpec::Tool.new("ping", "Pings")

      wire(protocol.render_tools(GeminiSpec.tools(tool))).should eq(
        json(%([{"functionDeclarations": [{"name": "ping", "description": "Pings"}]}])))
    end

    it "merges provider options into the declaration" do
      tool = GeminiSpec::Tool.new("search", "Searches", provider_options: json(%({"behavior": "BLOCKING"})).as_h)

      declaration = wire(protocol.render_tools(GeminiSpec.tools(tool)))[0]["functionDeclarations"][0]

      declaration.should eq(json(%({"name": "search", "description": "Searches", "behavior": "BLOCKING"})))
    end

    # Addition: the schema of a tool that declares its parameters.
    it "builds the schema from the declared parameters" do
      tool = CityLookup.new

      declaration = wire(protocol.declaration(tool))

      declaration["name"].should eq(tool.name)
      declaration["description"].should eq("Looks up a city")
      schema = declaration["parametersJsonSchema"]
      schema["type"].should eq("object")
      schema["properties"]["city"]["type"].should eq("string")
      schema["properties"]["city"]["description"].should eq("City name")
      schema["required"].should eq(json(%(["city"])))
    end

    # Addition: the tools and the tool choice in a request.
    it "sends the declarations and the tool choice with a request" do
      tool = GeminiSpec::Tool.new("lookup", "Looks up")
      payload = protocol("gemini-2.5-flash").render_payload([GeminiSpec.user("Hi")],
        tools: GeminiSpec.tools(tool), temperature: nil, model: GeminiSpec.model,
        tool_prefs: json(%({"choice": "lookup"})).as_h)

      payload["tools"].should eq(json(%([{"functionDeclarations": [{"name": "lookup", "description": "Looks up"}]}])))
      payload["toolConfig"].should eq(
        json(%({"functionCallingConfig": {"mode": "any", "allowedFunctionNames": ["lookup"]}})))
    end
  end

  describe "#parse_tool_calls on malformed responses" do
    it "is nil for a response Gemini did not send" do
      protocol.parse_tool_calls(nil).should be_nil
      protocol.parse_tool_calls(JSON::Any.new("not a hash")).should be_nil
      protocol.parse_tool_calls(json(%({"candidates": []}))).should be_nil
      protocol.parse_tool_calls(json(%({"candidates": [{"content": {}}]}))).should be_nil
    end

    # Addition: parts without a function call.
    it "is nil when no part is a function call" do
      protocol.parse_tool_calls(json(%({"candidates": [{"content": {"parts": [{"text": "Hi"}]}}]}))).should be_nil
    end
  end

  describe "#multimodal_function_responses_supported?" do
    it "reads the generation off the Gemini id" do
      protocol.multimodal?("gemini-2.5-flash").should be_false
      protocol.multimodal?("gemini-2.5-pro").should be_false
      protocol.multimodal?("gemini-3-flash-preview").should be_true
      protocol.multimodal?("gemini-3.6-flash").should be_true
    end

    it "treats the latest aliases as the newest generation" do
      protocol.multimodal?("gemini-flash-latest").should be_true
      protocol.multimodal?("gemini-pro-latest").should be_true
      protocol.multimodal?("gemini-flash-lite-latest").should be_true
    end

    it "reads no generation out of an id that names none" do
      protocol.multimodal?("gemini-omni-flash-preview").should be_false
      protocol.multimodal?("deep-research-max-preview-04-2026").should be_false
      protocol.multimodal?("openai/gpt-oss-120b-maas").should be_false
      protocol.multimodal?("moonshotai/kimi-k2-thinking-maas").should be_false
      protocol.multimodal?(nil).should be_false
    end

    # Addition: the id of a registry entry.
    it "reads the id of a model" do
      protocol.multimodal?(GeminiSpec.model("gemini-3-pro-preview")).should be_true
      protocol.multimodal?(GeminiSpec.model("gemini-2.0-flash")).should be_false
      protocol.multimodal?(GeminiSpec.model("gemini-10-flash")).should be_true
    end
  end

  describe "tool parameter schemas" do
    it "sends the schema as parametersJsonSchema" do
      schema = %({"type": "object", "properties": {"city": {"type": "string"}}, "required": ["city"]})

      declared(schema).should eq(
        json(%({"name": "lookup", "description": "Looks up", "parametersJsonSchema": #{schema}})))
    end

    it "keeps an anyOf union intact instead of collapsing it" do
      union = %({"anyOf": [{"type": "integer", "minimum": 1}, {"type": "string", "pattern": "^[a-z]+$"}]})
      schema = %({"type": "object", "properties": {"id": #{union}}})

      declared(schema)["parametersJsonSchema"]["properties"]["id"].should eq(json(union))
    end

    it "keeps type unions, references, and constraints the converter dropped" do
      schema = %({"type": "object", "additionalProperties": false,
        "$defs": {"Tag": {"type": "string", "minLength": 2}},
        "properties": {"count": {"type": ["integer", "null"], "multipleOf": 2}, "tag": {"$ref": "#/$defs/Tag"}}})

      declared(schema)["parametersJsonSchema"].should eq(json(schema))
    end
  end

  describe "#build_tool_config" do
    it "maps every tool choice Gemini understands" do
      wire(protocol.tool_config("auto")).should eq(json(%({"functionCallingConfig": {"mode": "auto"}})))
      wire(protocol.tool_config("none")).should eq(json(%({"functionCallingConfig": {"mode": "none"}})))
      wire(protocol.tool_config("required")).should eq(json(%({"functionCallingConfig": {"mode": "any"}})))
      wire(protocol.tool_config("lookup")).should eq(
        json(%({"functionCallingConfig": {"mode": "any", "allowedFunctionNames": ["lookup"]}})))
    end
  end

  # Addition: the placeholder signature a step of the current turn gets.
  describe "#sign_step" do
    it "gives the first function call a placeholder signature when it has none" do
      parts = [json(%({"text": "Working"})).as_h, json(%({"functionCall": {"name": "a", "args": {}}})).as_h,
               json(%({"functionCall": {"name": "b", "args": {}}})).as_h]

      signed = protocol.sign_step(parts)

      signed.map { |part| part["thoughtSignature"]?.try(&.as_s) }.should eq(
        [nil, "skip_thought_signature_validator", nil])
      parts[1].has_key?("thoughtSignature").should be_false
    end

    it "leaves a signed step and a step without calls as they are" do
      signed = [json(%({"functionCall": {"name": "a", "args": {}}, "thoughtSignature": "sig"})).as_h]
      text = [json(%({"text": "Hi"})).as_h]

      protocol.sign_step(signed).should eq(signed)
      protocol.sign_step(text).should eq(text)
    end
  end
end
