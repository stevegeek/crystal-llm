# ported from lib/ruby_llm/code_execution/program_call.rb @ ruby_llm 2.3.0
module CrystalLLM
  class CodeExecution < Tool
    # A tool call made by the code of a `run_code` call. No message holds
    # it: its Program keeps what the chat knows about it in `entry`, which
    # is saved with the `run_code` call while that waits for a person.
    #
    # :nodoc:
    class ProgramCall < ToolCall
      # What the call waits on, as Chat saves it for any paused call. The
      # fiber running the call sets it, so it reaches `entry` only after.
      property input : Hash(String, JSON::Any)?

      getter entry : Hash(String, JSON::Any)

      def initialize(@entry : Hash(String, JSON::Any))
        approved = Support::JSONValue.dig?(@entry, "decision", "arguments").try(&.as_h?)
        super(id: @entry["id"].as_s, name: @entry["name"].as_s, namespace: @entry["namespace"]?.try(&.as_s?),
          arguments: approved || @entry["arguments"])
        @input = @entry["input"]?.try(&.as_h?)
      end

      def finish : Nil
        entry.delete("started")
        if input = @input
          entry["input"] = JSON::Any.new(input)
        else
          entry.delete("input")
        end
      end
    end
  end
end
