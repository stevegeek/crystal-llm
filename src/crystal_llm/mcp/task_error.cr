# ported from lib/ruby_llm/mcp/task_error.rb @ ruby_llm 2.3.0
require "json"
require "./error"

module CrystalLLM
  class MCP
    # Raised when a task failed or was cancelled. `to_h` is the task as it
    # ended, which a chat saves with the tool call so its next run gives the
    # model the failure.
    #
    # :nodoc:
    class TaskError < Error
      @task : Task

      def initialize(message : String? = nil, *, @task : Task, code : Int? = nil, data : JSON::Any? = nil,
                     provider_message : String? = nil)
        super(message, code: code, data: data, provider_message: provider_message)
      end

      # Whether the tool call saved with *state* waited on this task.
      def ends?(state : Hash(String, JSON::Any)?) : Bool
        Support::JSONValue.string?(Support::JSONValue.dig?(state, "task", "taskId")) == @task.id
      end

      def to_h : Hash(String, JSON::Any)
        @task.to_h
      end
    end
  end
end
