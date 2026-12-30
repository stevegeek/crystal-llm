# ported from lib/ruby_llm/tools/wait.rb @ ruby_llm 2.3.0
require "../tool"

module CrystalLLM
  module Tools
    # The `wait` tool a chat gives the model on a provider that takes the
    # results of background calls later (see `Tool.background`). The model
    # calls it when its next step needs a result that hasn't arrived, and
    # the call pauses on a Task, so no process waits, until a result
    # arrives.
    #
    # :nodoc:
    class Wait < Tool
      ARRIVED = "A result arrived."
      IDLE    = "No call is running."
      STARTED = "The call you started in this response is still running. Call wait again if your next step " \
                "needs its result."
      WAITING = "Waiting for a call that is still running"
      NO_NEWS = "No news. The wait ended when the user sent a message. If a message from the user follows that " \
                "you have not answered and it needs a tool call, make that call now. Otherwise write your reply " \
                "in a response with no call, even if you can only say that the work is still running. Do not " \
                "call wait in that response."

      description "Waits until a call that is still running has a result. Call it only when your next step " \
                  "needs that result."

      def self.tool_name : String
        "wait"
      end

      # *running* answers whether any background call runs, *waitable*
      # whether one was running before the latest response, and *arrived*
      # whether a result came in after the given wait call.
      def initialize(*, @running : Proc(Bool), @waitable : Proc(Bool), @arrived : Proc(ToolCall?, Bool))
      end

      def parameters_schema : Hash(String, JSON::Any)?
        {
          "type"                 => JSON::Any.new("object"),
          "properties"           => JSON::Any.new({} of String => JSON::Any),
          "additionalProperties" => JSON::Any.new(false),
        }
      end

      def call(arguments : Hash(String, JSON::Any), *, tool_call : ToolCall? = nil) : ToolResult
        settle(tool_call) || Task.new(status_message: WAITING)
      end

      def resume(task : Task, arguments : Hash(String, JSON::Any))
        settle(task.tool_call) || task
      end

      private def settle(tool_call : ToolCall?) : String?
        return ARRIVED if @arrived.call(tool_call)
        return IDLE unless @running.call

        STARTED unless @waitable.call
      end
    end
  end
end
