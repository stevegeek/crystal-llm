# ported from lib/ruby_llm/mcp/task.rb @ ruby_llm 2.3.0
require "json"
require "../task"
require "./error"
require "./result"
require "./task_error"

module CrystalLLM
  class MCP
    # A tool call that an MCP server runs in the background, as the Tasks
    # extension describes. Declare `MCP.extension :tasks`, and a server may
    # answer a long call with a task instead of a result.
    #
    # A chat never waits for a task. It pauses the tool call, and
    # `Chat#pending_tasks` returns the tasks it waits on. `refresh` checks on
    # a task once; `Chat#complete` checks on every one again and resumes the
    # chat once they are done:
    #
    #     task = chat.pending_tasks.first.as(CrystalLLM::MCP::Task)
    #     task.refresh
    #     task.status         # => "working"
    #     task.status_message # => "Rendering page 3 of 12"
    #     task.poll_interval  # => 5.0
    #
    # `MCP#call` waits for the task of a tool you call directly.
    class Task < CrystalLLM::Task
      # The task's id on its server.
      getter id : String?

      # :nodoc:
      getter answered : Array(String)

      @wire : Hash(String, JSON::Any)

      # :nodoc:
      def self.load(mcp : MCP?, state : Hash(String, JSON::Any), *, tool_call : ToolCall? = nil) : Task
        new(mcp, state["task"].as_h, answered: Support::JSONValue.strings(state["answered"]?), tool_call: tool_call)
      end

      # :nodoc:
      def initialize(@mcp : MCP?, data : Hash(String, JSON::Any), *, answered : Array(String)? = nil,
                     tool_call : ToolCall? = nil)
        super(tool_call: tool_call)
        @wire = data
        @id = Support::JSONValue.string?(data["taskId"]?)
        @answered = answered || [] of String
      end

      # The task's state: "working", "input_required", "completed", "failed",
      # or "cancelled".
      def status : String
        data["status"].as_s
      end

      # What the server says about the task's state, such as how far it got,
      # or nil.
      def status_message : String?
        Support::JSONValue.string?(data["statusMessage"]?)
      end

      # How many seconds the server asks you to wait before checking on the
      # task again, or nil.
      def poll_interval : Float64?
        Support::JSONValue.float?(data["pollIntervalMs"]?).try { |milliseconds| milliseconds / 1000.0 }
      end

      # The task as the server last described it.
      def data : Hash(String, JSON::Any)
        @wire
      end

      # When the server may forget the task, as a Time, or nil when it keeps
      # the task for good.
      def expires_at : Time?
        ttl = Support::JSONValue.float?(data["ttlMs"]?) || return
        created = Support::JSONValue.string?(data["createdAt"]?) || return
        Time.parse_iso8601(created) + (ttl / 1000.0).seconds
      end

      # Returns the MCP::Result once the task `succeeded?`, and nil until then.
      # Raises MCP::Error when the task failed or was cancelled.
      def result : Result?
        raise error if failed? || cancelled?

        Result.new(data["result"]?) if succeeded?
      end

      # Checks on the task once and returns `self`, which now tells whether
      # the task is `complete?` and how soon to check again. Does nothing once
      # the task is `complete?`.
      def refresh : self
        @wire = connected.poll_task(id) unless complete?
        self
      end

      # Checks on the task until it is `complete?`, sleeping `poll_interval`
      # seconds in between, and returns `self`. Answers the server's requests
      # for input with `MCP.before_input_request` callbacks. *timeout*
      # defaults to the server's `MCP.timeout`, and the task is cancelled when
      # it runs out or the chat is cancelled.
      #
      # Raises MCP::Error when the task fails or the time runs out, and
      # MCP::InputRequiredError when no callback answers a request.
      def wait(*, timeout : Number? = nil, interval : Number? = nil) : self
        connected.await_task(self, timeout: timeout.try(&.to_f64), interval: interval.try(&.to_f64))
        self
      end

      # Asks the server to cancel the task, and returns `self`. The server may
      # still finish it, so check with `refresh`.
      def cancel : self
        connected.cancel_task(id) unless complete?
        self
      end

      # :nodoc:
      def error : Error
        details = Support::JSONValue.hash?(data["error"]?) || {} of String => JSON::Any
        reported = Support::JSONValue.string?(details["message"]?) || status_message
        TaskError.new(reported ? nil : "Task #{id} was #{status}", task: self, provider_message: reported,
          code: Support::JSONValue.integer?(details["code"]?), data: details["data"]?)
      end

      # :nodoc:
      def record_answers(keys : Array(String)) : Nil
        @answered |= keys
      end

      # :nodoc:
      def to_h : Hash(String, JSON::Any)
        state = {"task" => JSON::Any.new(data)}
        state["answered"] = JSON::Any.new(answered.map { |key| JSON::Any.new(key) }) unless answered.empty?
        state
      end

      private def connected : MCP
        @mcp || raise ConfigurationError.new("Connect the MCP that runs task #{id} with with_mcp to reach it")
      end

      private def inspect_attributes
        {id: id, status: status, status_message: status_message}
      end
    end
  end
end
