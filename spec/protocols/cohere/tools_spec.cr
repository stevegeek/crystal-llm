# ported from spec/ruby_llm/protocols/cohere/tools_spec.rb @ ruby_llm 2.2.3.

require "../cohere_helper"

private class CohereWeatherTool < CrystalLLM::Tool
  description "Looks up the weather"
  parameter :city, description: "The city to look up"

  def execute(city : String)
    city
  end
end

private def tools
  CrystalLLM::Protocols::Cohere::Tools
end

private def parse(arguments : String, finish_reason : String? = nil)
  tools.parse_tool_calls(JSON.parse({[{id: "abc", function: {name: "now", arguments: arguments}}]}.first.to_json),
    finish_reason: finish_reason).not_nil!
end

private def tool_message(content : String, **options) : CrystalLLM::Message
  CrystalLLM::Message.new(**options, role: "tool", content: content, tool_call_id: "abc")
end

describe CrystalLLM::Protocols::Cohere::Tools do
  describe ".function_for" do
    it "renders a function tool" do
      tools.function_for(CohereWeatherTool.new).should eq(JSON.parse(<<-JSON).as_h)
        {"type": "function", "function": {"name": "cohere_weather", "description": "Looks up the weather",
          "parameters": {"type": "object",
            "properties": {"city": {"type": "string", "description": "The city to look up"}},
            "required": ["city"], "additionalProperties": false}}}
        JSON
    end

    it "drops the strict keyword, which Cohere sets on the request instead" do
      tools.function_for(CohereWeatherTool.new)["function"]["parameters"].as_h.has_key?("strict").should be_false
    end

    it "sends an empty schema for a tool without parameters and leaves out a missing description" do
      tools.function_for(CohereSpec::Tool.new("now")).to_json
        .should eq(%({"type":"function","function":{"name":"now","parameters":{"type":"object","properties":{},"required":[]}}}))
    end

    it "merges provider options into the definition" do
      tool = CohereSpec::Tool.new("weather", "Looks up the weather",
        provider_options: JSON.parse(%({"function": {"description": "Custom"}})).as_h)

      tools.function_for(tool)["function"]["description"].should eq("Custom")
    end
  end

  describe ".build_tool_choice" do
    it "maps the choices Cohere accepts" do
      tools.build_tool_choice(nil).should be_nil
      tools.build_tool_choice(:auto).should be_nil
      tools.build_tool_choice(:required).should eq("REQUIRED")
      tools.build_tool_choice(JSON::Any.new("none")).should eq("NONE")
    end

    it "refuses to pin a named tool, which Cohere cannot do" do
      expect_raises(ArgumentError, /accepts :auto, :required, or :none, got :cohere_weather/) do
        tools.build_tool_choice(:cohere_weather)
      end
    end
  end

  describe ".render_tool_calls" do
    it "renders assistant tool calls with JSON string arguments" do
      calls = [CrystalLLM::ToolCall.new(id: "abc", name: "cohere_weather",
        arguments: {"city" => JSON::Any.new("Berlin")})]

      tools.render_tool_calls(calls).to_json.should eq(
        %([{"id":"abc","type":"function","function":{"name":"cohere_weather","arguments":"{\\"city\\":\\"Berlin\\"}"}}]))
    end
  end

  describe ".render_tool_result" do
    it "renders plain output as a tool message" do
      tools.render_tool_result(tool_message(%({"temp": 20}))).to_json
        .should eq(%({"role":"tool","tool_call_id":"abc","content":"{\\"temp\\": 20}"}))
    end

    it "renders search results as citable document blocks" do
      results = CrystalLLM::SearchResults.new(title: "Ruby Facts", url: "https://example.com/ruby", text: "Matz, 1993.")

      tools.render_tool_result(tool_message(results.to_json))["content"].should eq(JSON.parse(<<-JSON))
        [{"type": "document", "document": {"id": "https://example.com/ruby",
          "data": {"title": "Ruby Facts", "text": "Matz, 1993.", "url": "https://example.com/ruby"}}}]
        JSON
    end

    it "identifies a search result document by its source_id in place of its url" do
      results = CrystalLLM::SearchResults.new(title: "Ruby Facts", url: "https://example.com/ruby",
        source_id: "gid://app/Document/42", text: "Matz, 1993.")

      tools.render_tool_result(tool_message(results.to_json))["content"][0]["document"].should eq(JSON.parse(<<-JSON))
        {"id": "gid://app/Document/42",
         "data": {"title": "Ruby Facts", "text": "Matz, 1993.", "url": "https://example.com/ruby"}}
        JSON
    end

    it "sends the text and the text attachments of a tool result as blocks" do
      message = tool_message("Fetched.", attachments: [CohereSpec.text_file])

      content = tools.render_tool_result(message)["content"].as_a

      content.size.should eq(2)
      content.first.to_json.should eq(%({"type":"text","text":"Fetched."}))
      content.last["text"].as_s.should contain("facts.txt")
    end

    it "refuses a tool result attachment that is not text" do
      expect_raises(CrystalLLM::UnsupportedAttachmentError) do
        tools.render_tool_result(tool_message("Fetched.", attachments: [CohereSpec.image]))
      end
    end
  end

  describe "#supported_message_attachment?" do
    it "takes text alone from a tool and what a user message takes otherwise" do
      protocol = CohereSpec.protocol

      protocol.supported_message_attachment?(tool_message("x"), CohereSpec.image).should be_false
      protocol.supported_message_attachment?(tool_message("x"), CohereSpec.text_file).should be_true
      protocol.supported_message_attachment?(CohereSpec.user("x"), CohereSpec.image).should be_true
      protocol.supported_message_attachment?(CohereSpec.user("x"), CohereSpec.pdf).should be_false
    end
  end

  describe ".parse_tool_calls" do
    it "keys parsed calls by id" do
      calls = tools.parse_tool_calls(JSON.parse(<<-JSON)).not_nil!
        [{"id": "abc", "type": "function",
          "function": {"name": "cohere_weather", "arguments": "{\\"city\\": \\"Berlin\\"}"}}]
        JSON

      calls["abc"].name.should eq("cohere_weather")
      calls["abc"].arguments.should eq({"city" => JSON::Any.new("Berlin")})
    end

    it "treats empty arguments as no arguments" do
      parse("")["abc"].arguments.should be_empty
    end

    it "reads null arguments as none and refuses other values that are not objects" do
      parse("null")["abc"].malformed_arguments?.should be_false
      parse(%("x"))["abc"].malformed_arguments.should eq(%("x"))
    end

    it "keeps arguments that are not valid JSON on a call with empty arguments" do
      calls = parse(%({"city":), "tool_calls")

      calls["abc"].arguments.should be_empty
      calls["abc"].malformed_arguments.should eq(%({"city":))
    end

    it "raises ToolCallTruncatedError for arguments the token limit cut off" do
      expect_raises(CrystalLLM::ToolCallTruncatedError) { parse(%({"city":), "max_tokens") }
    end

    it "returns nil when there are no tool calls" do
      tools.parse_tool_calls(nil).should be_nil
      tools.parse_tool_calls(JSON.parse("[]")).should be_nil
    end
  end
end
