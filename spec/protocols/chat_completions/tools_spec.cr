# ported from spec/ruby_llm/protocols/chat_completions/tools_spec.rb @ ruby_llm 2.3.0.

require "../../spec_helper"
require "../../support/openai_provider"

private alias Tools = CrystalLLM::Protocols::ChatCompletions::Tools

private def parse(json : String, **options)
  Tools.parse_tool_calls(JSON.parse(json), **options)
end

private def call(arguments : String) : String
  %([{"id": "call_1", "function": {"name": "now", "arguments": #{arguments.to_json}}}])
end

describe CrystalLLM::Protocols::ChatCompletions::Tools do
  describe ".parse_tool_calls" do
    it "rejects two calls with the same ID in one response" do
      calls = %w[Paris London].map do |city|
        {id: "call_1", function: {name: "weather", arguments: {city: city}.to_json}}
      end

      expect_raises(CrystalLLM::Error, /Duplicate tool call ID in one response/) do
        parse(calls.to_json)
      end
    end

    it "gives each call sent without an ID its own" do
      function = %("function": {"name": "weather", "arguments": "{}"})
      calls = parse(%([{#{function}}, {"id": null, #{function}}, {"id": "", #{function}}])).not_nil!

      ids = calls.values.map(&.provider_call_id)

      ids.all?(&.presence).should be_true
      ids.uniq.size.should eq(3)
    end

    it "parses tool calls without thought signatures" do
      result = parse(%([{"id": "call_123", "function": {"name": "weather",
        "arguments": "{\\"location\\":\\"Berlin\\"}"}}])).not_nil!

      result.size.should eq(1)
      call = result["call_123"]
      call.name.should eq("weather")
      call.arguments.should eq({"location" => JSON::Any.new("Berlin")})
      call.thought_signature.should be_nil
      call.id.should be_nil
      call.provider_call_id.should eq("call_123")
    end

    it "extracts thought signatures from extra_content.google.thought_signature" do
      result = parse(%([{"id": "call_456", "function": {"name": "weather", "arguments": "{}"},
        "extra_content": {"google": {"thought_signature": "sig_abc123"}}}])).not_nil!

      result["call_456"].thought_signature.should eq("sig_abc123")
    end

    it "handles multiple tool calls with thought signatures" do
      result = parse(%([
        {"id": "call_1", "function": {"name": "tool_a", "arguments": "{}"},
         "extra_content": {"google": {"thought_signature": "sig_first"}}},
        {"id": "call_2", "function": {"name": "tool_b", "arguments": "{}"}}])).not_nil!

      result["call_1"].thought_signature.should eq("sig_first")
      result["call_2"].thought_signature.should be_nil
    end

    it "returns nil for empty or nil input" do
      Tools.parse_tool_calls(nil).should be_nil
      parse("[]").should be_nil
      parse("null").should be_nil
    end

    it "reads null arguments as none and keeps other values that are not objects as malformed" do
      parse(call("null")).not_nil!["call_1"].malformed_arguments?.should be_false
      [%("x"), "5", "[1]"].each do |arguments|
        tool_call = parse(call(arguments)).not_nil!["call_1"]
        tool_call.arguments.should be_empty
        tool_call.malformed_arguments.should eq(arguments)
      end
    end

    it "raises ToolCallTruncatedError for arguments the token limit cut off" do
      response = OpenAISpec.response({} of String => String)

      error = expect_raises(CrystalLLM::ToolCallTruncatedError) do
        parse(%([{"id": "call_1", "function": {"name": "move", "arguments": "{\\"from\\":\\"a.txt\\",\\"to"}}]),
          response: response, finish_reason: "max_tokens")
      end
      error.response.should be(response)
      error.cause.should be_a(JSON::ParseException)
    end

    it "keeps arguments that are not valid JSON on a call with empty arguments" do
      calls = parse(%([{"id": "call_123", "function": {"name": "weather",
        "arguments": "{\\"location\\":\\"Berlin\\""}}]), finish_reason: "tool_calls").not_nil!

      calls["call_123"].arguments.should be_empty
      calls["call_123"].malformed_arguments.should eq(%({"location":"Berlin"))
    end

    it "keys streamed calls by index and keeps the argument text as it arrives" do
      calls = parse(%([{"index": 0, "id": "call_1", "function": {"name": "weather", "arguments": "{\\"lo"}},
        {"index": 1, "function": {"arguments": "x"}}]), parse_arguments: false, stream_keys: true).not_nil!

      calls.keys.should eq([0_i64, 1_i64])
      calls[0_i64].arguments_fragment.should eq(%({"lo))
      calls[0_i64].streaming_arguments?.should be_true
      calls[1_i64].provider_call_id.should be_nil
      calls[1_i64].arguments_fragment.should eq("x")
    end
  end

  describe ".render_tool_calls" do
    it "formats tool calls without thought signatures" do
      tool_call = CrystalLLM::ToolCall.new(id: "call_123", name: "weather",
        arguments: {"location" => JSON::Any.new("Berlin")})

      Tools.render_tool_calls([tool_call]).should eq(JSON.parse(%([{"id": "call_123", "type": "function",
        "function": {"name": "weather", "arguments": "{\\"location\\":\\"Berlin\\"}"}}])).as_a)
    end

    it "includes extra_content.google.thought_signature when present" do
      tool_call = CrystalLLM::ToolCall.new(id: "call_456", name: "weather",
        arguments: {"location" => JSON::Any.new("Paris")}, thought_signature: "sig_xyz789")

      Tools.render_tool_calls([tool_call]).should eq(JSON.parse(%([{"id": "call_456", "type": "function",
        "function": {"name": "weather", "arguments": "{\\"location\\":\\"Paris\\"}"},
        "extra_content": {"google": {"thought_signature": "sig_xyz789"}}}])).as_a)
    end

    it "formats multiple tool calls preserving their signatures" do
      tool_calls = [
        CrystalLLM::ToolCall.new(id: "call_1", name: "tool_a", thought_signature: "sig_first"),
        CrystalLLM::ToolCall.new(id: "call_2", name: "tool_b"),
      ]

      result = Tools.render_tool_calls(tool_calls).not_nil!

      first_call = result.find! { |rendered| rendered["id"] == "call_1" }
      second_call = result.find! { |rendered| rendered["id"] == "call_2" }
      first_call["extra_content"].should eq(JSON.parse(%({"google": {"thought_signature": "sig_first"}})))
      second_call.as_h.has_key?("extra_content").should be_false
    end

    it "sends the provider's id of a call when it has one" do
      tool_call = CrystalLLM::ToolCall.new(id: "local_1", provider_call_id: "call_9", name: "now")

      Tools.render_tool_calls([tool_call]).not_nil!.first["id"].should eq("call_9")
    end

    it "returns nil for empty or nil input" do
      Tools.render_tool_calls(nil).should be_nil
      Tools.render_tool_calls([] of CrystalLLM::ToolCall).should be_nil
    end
  end

  describe ".parse_tool_call_thought_signature" do
    it "extracts signature from nested structure" do
      tool_call = JSON.parse(%({"extra_content": {"google": {"thought_signature": "test_sig"}}}))

      Tools.parse_tool_call_thought_signature(tool_call).should eq("test_sig")
    end

    it "returns nil when extra_content is missing" do
      Tools.parse_tool_call_thought_signature(JSON.parse(%({"id": "call_1"}))).should be_nil
    end

    it "returns nil when google key is missing" do
      Tools.parse_tool_call_thought_signature(JSON.parse(%({"extra_content": {}}))).should be_nil
    end

    it "returns nil when thought_signature is missing" do
      Tools.parse_tool_call_thought_signature(JSON.parse(%({"extra_content": {"google": {}}}))).should be_nil
    end
  end

  describe ".tool_for" do
    it "renders a function definition from the tool's schema" do
      schema = JSON.parse(%({"type": "object", "properties": {"city": {"type": "string"}},
        "required": ["city"]})).as_h
      tool = OpenAISpec::Tool.new("weather", "Looks up the weather", schema)

      JSON::Any.new(Tools.tool_for(tool)).should eq(JSON.parse(%({"type": "function", "function": {
        "name": "weather", "description": "Looks up the weather", "parameters": {"type": "object",
        "properties": {"city": {"type": "string"}}, "required": ["city"]}}})))
    end

    it "falls back to an empty strict schema for a tool without parameters" do
      definition = Tools.tool_for(OpenAISpec::Tool.new("now"))

      definition["function"]["parameters"].should eq(JSON.parse(%({"type": "object", "properties": {},
        "required": [], "additionalProperties": false, "strict": true})))
    end

    it "merges the tool's provider options over the definition" do
      tool = OpenAISpec::Tool.new("now", "Tells the time",
        provider_options: JSON.parse(%({"function": {"strict": true}})).as_h)

      definition = Tools.tool_for(tool)

      definition["function"]["strict"].should eq(true)
      definition["function"]["name"].should eq("now")
    end
  end

  describe ".build_tool_choice" do
    it "passes the modes through and names any other choice as a function" do
      %w[auto none required].each { |mode| Tools.build_tool_choice(mode).should eq(mode) }
      Tools.build_tool_choice(:required).should eq("required")
      Tools.build_tool_choice(JSON::Any.new("weather"))
        .should eq(JSON.parse(%({"type": "function", "function": {"name": "weather"}})))
    end
  end
end
