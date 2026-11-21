# Runs a tool the way a chat runs one, for specs of Tool that need no chat:
# the composition of `Chat#invoke_tool` and `Chat#rescuing_tool` in ruby_llm.
# A call that asks a question pauses; `answer` or `decline` its pending
# questions and `run` again to resume it.
class ToolRunner
  getter tool : CrystalLLM::Tool
  getter input : Hash(String, JSON::Any)? = nil
  getter result : CrystalLLM::ToolResult? = nil
  getter? finished : Bool = false

  def initialize(@tool : CrystalLLM::Tool, @arguments = {} of String => JSON::Any,
                 @tool_call : CrystalLLM::ToolCall? = nil)
  end

  def self.run(tool : CrystalLLM::Tool, **arguments) : ToolRunner
    new(tool, CrystalLLM::Support::JSONValue.object(**arguments)).tap(&.run)
  end

  # Runs or resumes the call. Returns its result, or nil when it paused.
  def run : CrystalLLM::ToolResult?
    input = @input
    tool = @tool
    result = CrystalLLM::Tool.asking(tool, input) do
      CrystalLLM::Tool.halting do
        begin
          input ? tool.resume_call(input, @arguments, tool_call: @tool_call) : tool.call(@arguments, tool_call: @tool_call)
        rescue error : CrystalLLM::InputRequiredError | CrystalLLM::CancelledError | CrystalLLM::Tool::HaltSignal
          raise error
        rescue error : Exception
          tool.rescue_with_handler(error)
        end
      end
    end
    @input = nil
    @finished = true
    @result = result
  rescue error : CrystalLLM::InputRequiredError
    @input = error.to_h
    nil
  end

  # The text of the result, as a tool result message carries it.
  def content : String?
    @result.try { |result| CrystalLLM::Tool.split_result(result)[0] }
  end

  def pending_questions : Array(CrystalLLM::Question)
    requests = @input.try(&.["requests"]?).try(&.as_a?) || [] of JSON::Any
    requests.map(&.as_h).reject(&.has_key?("response")).map { |data| CrystalLLM::Question.from_h(data) }
  end

  def pending_question : CrystalLLM::Question
    pending_questions.first
  end

  # Answers the pending question, as `Chat#answer` records it, and resumes.
  def answer(value = nil, **values) : CrystalLLM::ToolResult?
    question = pending_question
    given = value.nil? ? nil : CrystalLLM::Support::JSONValue.any(value)
    settle(question, question.response_to(given, CrystalLLM::Support::JSONValue.object(**values)))
  end

  def decline(note = nil) : CrystalLLM::ToolResult?
    settle(pending_question, CrystalLLM::Question.declined(note))
  end

  private def settle(question : CrystalLLM::Question, response : Hash(String, JSON::Any)) : CrystalLLM::ToolResult?
    @input = question.answered_input(@input.not_nil!, response)
    run
  end
end
