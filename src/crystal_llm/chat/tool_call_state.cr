# ported from lib/ruby_llm/chat/tool_call_state.rb @ ruby_llm 2.2.3
module CrystalLLM
  class Chat
    # Holds what a chat knows about its tool calls beyond the transcript, in
    # memory. A copy of the chat gets a copy of the state (`dup`). A
    # persistence integration swaps in a subclass that keeps it on the tool
    # call records, so any process can read it.
    #
    # :nodoc:
    class ToolCallState
      # The tool a remembered approval applies to: its namespace and name.
      alias Identity = {String?, String}

      # What a paused call waits on, as `InputRequiredError#to_h` or
      # `Task#to_h` gave it.
      alias Input = Hash(String, JSON::Any)

      @inputs = {} of String? => Input
      @decisions = {} of String? => Bool
      @notes = {} of String? => JSON::Any
      @remembered = [] of Identity
      @spent_escalations = [] of String?
      @lock = Mutex.new

      def dup : self
        copy = self.class.allocate
        copy.initialize_copy(self)
        copy
      end

      protected def initialize_copy(source : ToolCallState) : Nil
        @inputs = source.@inputs.dup
        @decisions = source.@decisions.dup
        @notes = source.@notes.dup
        @remembered = source.@remembered.dup
        @spent_escalations = source.@spent_escalations.dup
        @lock = Mutex.new
      end

      def input(tool_call : ToolCall) : Input?
        @inputs[tool_call.id]?
      end

      def record_input(tool_call : ToolCall, input : Input?) : Input?
        if input
          @inputs[tool_call.id] = input
        else
          @inputs.delete(tool_call.id)
          nil
        end
      end

      # Replaces the input *tool_call* is paused on with what the block
      # returns for it, while the call is still paused. Answers recorded
      # from several fibers at once take turns, each on the input the one
      # before left.
      def settle(tool_call : ToolCall, & : Input -> Input) : Input?
        exclusively do
          if input = @inputs[tool_call.id]?
            @inputs[tool_call.id] = yield input
          end
        end
      end

      # Runs the block while no other fiber settles or decides through this
      # state, so a check and the write it leads to stay together.
      def exclusively(&)
        @lock.synchronize { yield }
      end

      def record_decision(id : String?, decision : Bool) : Bool
        @decisions[id] = decision
      end

      def decision(tool_call : ToolCall) : Bool?
        @decisions[tool_call.id]?
      end

      # The note a person gave when declining *tool_call*, kept apart from
      # its input so a declined call never looks paused on a question.
      def decline_note(tool_call : ToolCall) : JSON::Any?
        @notes[tool_call.id]?
      end

      def record_decline_note(tool_call : ToolCall, note : JSON::Any) : JSON::Any
        @notes[tool_call.id] = note
      end

      # Returns *arguments* as the JSON object *call* runs with, raising
      # ArgumentError for a call the provider runs, whose arguments no
      # approval can change.
      def self.approved_arguments(call : ToolCall, arguments : Hash(String, JSON::Any)) : Hash(String, JSON::Any)
        raise ArgumentError.new("#{call.name} runs on the provider, so its arguments cannot change") if call.remote?

        JSON.parse(arguments.to_json).as_h
      end

      def denied?(tool_call : ToolCall) : Bool
        decision(tool_call) == false
      end

      # Returns the identity a remembered approval of *call* applies to:
      # later calls to the same tool. A run_code call outside a namespace is
      # approved one call at a time.
      def self.remembered_identity(call : ToolCall) : Identity
        if call.name == CodeExecution.tool_name && call.namespace.nil?
          raise ArgumentError.new("#{call.name} calls are approved one at a time and cannot be remembered")
        end

        {call.namespace, call.name}
      end

      def remember(identity : Identity) : Array(Identity)
        @remembered << identity unless @remembered.includes?(identity)
        @remembered
      end

      def remembered?(call : ToolCall) : Bool
        @remembered.includes?({call.namespace, call.name})
      end

      def escalation_spent?(tool_call : ToolCall) : Bool
        @spent_escalations.includes?(tool_call.id)
      end

      def spend_escalation(tool_call : ToolCall) : Nil
        @spent_escalations << tool_call.id
      end

      # Claims the calls *requested*, by id, for this process, and returns
      # the ids it got: all of them, in memory. The block returns how long
      # each call may run, which a persisted state leases it for.
      def claim(requested : Array(String?), *, executing : Array(String?) = [] of String?,
                & : -> Hash(ToolCall, Int32 | Float64)) : Array(String?)
        requested
      end

      def concurrent? : Bool
        true
      end

      # Frees the claims on *ids* once their round ends, whether it ended
      # normally or by *stopped_by*, the error that stopped it. A round that
      # *finished* left only calls that paused unanswered.
      def release(ids : Array(String?), stopped_by : Exception? = nil, *, finished : Bool = false) : Nil
      end

      # Notes that *tool_call*, claimed with its round, starts running now.
      def started(tool_call : ToolCall) : Nil
      end

      # Whether *tool_call*, claimed with its round, had started in a
      # process that stopped before saving its result, so it is answered as
      # interrupted instead of running again.
      def interrupted?(tool_call : ToolCall) : Bool
        false
      end

      def running_elsewhere?(tool_call : ToolCall) : Bool
        false
      end
    end
  end
end
