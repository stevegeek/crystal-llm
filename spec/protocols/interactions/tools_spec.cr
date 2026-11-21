# ported from spec/ruby_llm/protocols/interactions/tools_spec.rb @ ruby_llm 2.2.3.

require "../interactions_helper"

private def j(text : String) : JSON::Any
  InteractionsSpec.json(text)
end

# The call parsed from a function_call step whose arguments are the JSON
# *arguments*, or absent when nil.
private def call(arguments : String?) : CrystalLLM::ToolCall
  step = j(%({"type": "function_call", "id": "c1", "name": "now"})).as_h
  step["arguments"] = j(arguments) if arguments
  CrystalLLM::Protocols::Interactions::Tools.parse_interaction_calls([JSON::Any.new(step)])["c1"]
end

describe CrystalLLM::Protocols::Interactions::Tools do
  describe ".parse_interaction_calls" do
    it "parses a JSON object string" do
      call(%("{\\"tz\\":\\"UTC\\"}")).arguments.should eq(j(%({"tz": "UTC"})).as_h)
    end

    it "returns {} for empty-string arguments" do
      call(%("")).arguments.should be_empty
    end

    it "returns {} for a missing arguments key" do
      call(nil).arguments.should be_empty
    end

    it "passes a Hash through unchanged" do
      call(%({"tz": "UTC"})).arguments.should eq(j(%({"tz": "UTC"})).as_h)
    end

    it "reads null arguments as none and keeps other values that are not objects as malformed" do
      call(%("null")).malformed_arguments?.should be_false
      call(%("\\"x\\"")).malformed_arguments.should eq(%("x"))
      call(%([1])).malformed_arguments.should eq("[1]")
    end

    it "keeps arguments that are not valid JSON on a call with empty arguments" do
      tool_call = call(%("{\\"tz\\":"))

      tool_call.arguments.should be_empty
      tool_call.malformed_arguments.should eq(%({"tz":))
    end

    it "raises ToolCallTruncatedError for arguments the token limit cut off" do
      step = j(%({"type": "function_call", "id": "c1", "name": "now", "arguments": "{\\"tz\\":"}))

      expect_raises(CrystalLLM::ToolCallTruncatedError) do
        CrystalLLM::Protocols::Interactions::Tools.parse_interaction_calls([step], finish_reason: "max_tokens")
      end
    end

    it "raises ToolCallTruncatedError when the token limit stops the last call before its arguments" do
      first = j(%({"type": "function_call", "id": "c1", "name": "now"}))
      last = j(%({"type": "function_call", "id": "c2", "name": "move", "arguments": ""}))
      tools = CrystalLLM::Protocols::Interactions::Tools

      tools.parse_interaction_calls([first, last], finish_reason: "tool_calls").size.should eq(2)
      expect_raises(CrystalLLM::ToolCallTruncatedError) do
        tools.parse_interaction_calls([first, last], finish_reason: "max_tokens")
      end
    end

    it "leaves out the calls the provider answered itself" do
      steps = [
        j(%({"type": "function_call", "id": "c1", "name": "now"})),
        j(%({"type": "function_result", "call_id": "c1", "result": "noon"})),
        j(%({"type": "function_call", "id": "c2", "name": "move"})),
      ]
      tools = CrystalLLM::Protocols::Interactions::Tools

      tools.interaction_answered_calls(steps).should eq(["c1"])
      tools.parse_interaction_calls(steps).keys.should eq(["c2"])
    end
  end

  describe ".render_interaction_choice" do
    it "maps the portable choices to the API's" do
      tools = CrystalLLM::Protocols::Interactions::Tools

      tools.render_interaction_choice("required").should eq("any")
      tools.render_interaction_choice(:auto).should eq("auto")
      tools.render_interaction_choice("none").should eq("none")
      tools.render_interaction_choice("multiply").should eq(j(%({"allowed_tools": {"mode": "any", "tools": ["multiply"]}})))
    end
  end
end
