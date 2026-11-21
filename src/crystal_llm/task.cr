# ported from lib/ruby_llm/task.rb @ ruby_llm 2.2.3
require "json"
require "./support/inspectable"
require "./support/deprecated_job_predicates"

module CrystalLLM
  # A tool call that finishes later. Return one from `Tool#execute` and a
  # chat pauses the call instead of waiting for it, the way it pauses for an
  # approval. `Chat#pending_tasks` returns the tasks it waits on, and each
  # `Chat#complete` hands every one back to its tool's `Tool#resume`, which
  # returns the call's result once it has one:
  #
  #     class RequestSignature < CrystalLLM::Tool
  #       description "Sends a contract for signature and reports when it is signed"
  #
  #       def execute(contract_id : String)
  #         envelope = Signatures.send_for_signature(Contract.find(contract_id))
  #         CrystalLLM::Task.new(status: :input_required, data: {"envelope_id" => envelope.id})
  #       end
  #
  #       def resume(task : CrystalLLM::Task, arguments : Hash(String, JSON::Any))
  #         envelope = Signatures.find(task.data["envelope_id"].as_s)
  #         envelope.signed? ? "Signed on #{envelope.signed_on}" : task
  #       end
  #     end
  #
  # A task is saved with its tool call as `to_h`, so a persisted chat can
  # pause in one process and resume in another. `MCP::Task` is the task of an
  # MCP tool call that a server runs in the background.
  #
  # Divergence: the status is a String ("working", "input_required",
  # "completed", "failed", or "cancelled"), given as a String or a Symbol.
  class Task
    include Support::Inspectable
    include Support::DeprecatedJobPredicates

    private FINISHED = %w[completed failed cancelled]
    private STATUSES = %w[working input_required] + FINISHED

    @status : String
    @status_message : String?
    @poll_interval : Float64?
    @data : Hash(String, JSON::Any)

    # The ToolCall paused on the task, when it came from a chat.
    getter tool_call : ToolCall?

    # Returns the Task that *state*, the Hash `to_h` returned, describes.
    # Raises KeyError when it holds no task or the task no status.
    def self.load(state : Hash(String, JSON::Any), *, tool_call : ToolCall? = nil) : Task
      task = state["task"].as_h
      new(status: task["status"].as_s, status_message: Support::JSONValue.string?(task["status_message"]?),
        poll_interval: Support::JSONValue.float?(task["poll_interval"]?),
        data: Support::JSONValue.hash?(task["data"]?) || {} of String => JSON::Any, tool_call: tool_call)
    end

    # Returns a task with *status*, "working" unless the call waits on a
    # person, "input_required". *data* is what `Tool#resume` needs to carry
    # the call on, as a Hash that serializes to JSON. Raises ArgumentError for
    # a status other than the five `status` lists.
    def initialize(*, status : String | Symbol = "working", status_message : String? = nil,
                   poll_interval : Number? = nil, data = {} of String => JSON::Any, tool_call : ToolCall? = nil)
      @status = status.to_s
      raise ArgumentError.new("Unknown task status: #{status.inspect}") unless STATUSES.includes?(@status)

      @status_message = status_message
      @poll_interval = poll_interval.try(&.to_f64)
      @data = Support::Utils.deep_dup(Support::JSONValue.any(data)).as_h? || {} of String => JSON::Any
      @tool_call = tool_call
    end

    # The task's state: "working", "input_required", "completed", "failed",
    # or "cancelled".
    def status : String
      @status
    end

    # What the task is doing, such as how far it got, or nil.
    def status_message : String?
      @status_message
    end

    # How many seconds to wait before checking on the task again, or nil.
    def poll_interval : Float64?
      @poll_interval
    end

    # The tool's own state for the task, a Hash with String keys that
    # serializes to JSON.
    def data : Hash(String, JSON::Any)
      @data
    end

    # Returns true when the task waits on a person, so checking on it changes
    # nothing until they act.
    def input_required? : Bool
      status == "input_required"
    end

    # Returns true once the task completed, failed, or was cancelled.
    def complete? : Bool
      FINISHED.includes?(status)
    end

    # Returns true when the task finished with a result.
    def succeeded? : Bool
      status == "completed"
    end

    # Returns true when the task failed with an error.
    def failed? : Bool
      status == "failed"
    end

    # Returns true when the task was cancelled before it finished.
    def cancelled? : Bool
      status == "cancelled"
    end

    # Checks on the task once and returns `self`. Subclasses that can check
    # on their work override it; the base implementation does nothing.
    def refresh : self
      self
    end

    # Stops the task and returns `self`. A chat calls it when it is cancelled
    # while the call waits. Subclasses that can stop their work override it;
    # the base implementation does nothing.
    def cancel : self
      self
    end

    # Returns the task as a Hash that serializes to JSON, which `Task.load`
    # turns back into the task.
    def to_h : Hash(String, JSON::Any)
      task = {} of String => JSON::Any
      task["status"] = JSON::Any.new(status)
      status_message.try { |message| task["status_message"] = JSON::Any.new(message) }
      poll_interval.try { |interval| task["poll_interval"] = JSON::Any.new(interval) }
      task["data"] = JSON::Any.new(data) unless data.empty?
      {"task" => JSON::Any.new(task)}
    end

    private def inspect_attributes
      {status: status, status_message: status_message}
    end
  end
end
