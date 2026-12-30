# ported from lib/ruby_llm/chat/background_calls.rb @ ruby_llm 2.3.0
module CrystalLLM
  class Chat
    # Tool calls that run while the model goes on, from a Tool declared with
    # `Tool.background` that returned a Task. The call's first result says
    # it is running, and the result it ends with follows in a later round,
    # once a response from the model came in between. The transcript holds
    # both results, and the Task persists on the call, so any process can
    # deliver the result. A provider that can't take a result later reads
    # each call with its final result in place of the first.
    #
    # :nodoc:
    module BackgroundCalls
      BACKGROUND_RESULT = "The call is still running. Its result follows in a later message."

      @wait_tool : Tools::Wait? = nil
      @background_polled = false
      @delivering = false

      # A person's message ends the wait the model called, so the model
      # answers it while the calls run.
      def end_waits_for_person : Nil
        response = pending_tool_response
        return unless response

        calls = pending_tool_calls(response).values
        return unless calls.all? { |call| tool_for(call).is_a?(Tools::Wait) && paused?(call) }

        calls.each do |call|
          record_tool_call_input(call, nil)
          run_before_message
          add_tool_result_message(call, Tools::Wait::NO_NEWS)
        end
      end

      private def background_call?(tool : Tool) : Bool
        tool.background? && @tool_call_state.background_results? && background_tool_calls?
      end

      private def background_tool_calls? : Bool
        @provider.background_tool_calls?(@model, protocol: @protocol)
      end

      private def run_in_background(tool_call : ToolCall, task : Task) : Tool::BackgroundResult
        record_tool_call_input(tool_call, task.to_h)
        Tool::BackgroundResult.new(task.status_message || BACKGROUND_RESULT)
      end

      private def wait_tool : Tools::Wait?
        return unless @tools.each_value.any?(&.background?) || messages.any?(&.background?)
        return unless background_tool_calls?

        @wait_tool ||= Tools::Wait.new(
          running: -> { !background_calls.empty? },
          waitable: -> { background_calls.any? { |call| response_since_result?(call) } },
          arrived: ->(tool_call : ToolCall?) { result_arrived_after?(tool_call) })
      end

      private def background_calls : Array(ToolCall)
        running = {} of String? => Bool
        messages.each do |message|
          next unless message.tool_result?

          if message.background?
            running[message.tool_call_id] = true
          else
            running.delete(message.tool_call_id)
          end
        end
        running.keys.compact_map { |id| find_tool_call(id) }
          .select { |call| tool_call_input(call).try(&.has_key?("task")) == true }
      end

      private def background_task_states : Array({ToolCall, Hash(String, JSON::Any)})
        states = [] of {ToolCall, Hash(String, JSON::Any)}
        background_calls.each do |tool_call|
          tool_call_input(tool_call).try { |state| states << {tool_call, state} }
        end
        states
      end

      private def background_waiting? : Bool
        answered? && !background_calls.empty?
      end

      private def in_call_order(tool_calls : Array(ToolCall)) : Array(ToolCall)
        return tool_calls if tool_calls.size < 2

        ids = messages.flat_map { |message| message.tool_calls.values.map(&.id) }
        tool_calls.sort_by { |tool_call| ids.rindex(tool_call.id) || -1 }
      end

      # The background calls whose Task a compaction must keep in the
      # request, with the call each result answers.
      private def open_background_messages : Array(Message)
        ids = background_calls.map(&.id)
        return [] of Message if ids.empty?

        messages.select { |message| message.tool_calls.values.any? { |call| ids.includes?(call.id) } }
      end

      private def deliver_background_results : Nil
        due = background_calls.select do |tool_call|
          (response_since_result?(tool_call) || turn_edge?) && !input_pending?(tool_call)
        end
        return if due.empty?

        ids = due.map(&.id)
        claimed = @tool_call_state.claim(ids, executing: ids) do
          leases = {} of ToolCall => Int32 | Float64
          due.each { |call| leases[call] = max_run_time_for(call) }
          leases
        end
        resume_background_calls(due.select { |tool_call| claimed.includes?(tool_call.id) }, claimed)
      end

      # A finished call keeps its Task until its result is saved, so a
      # later round delivers the result again if saving fails.
      private def resume_background_calls(tool_calls : Array(ToolCall), claimed : Array(String?)) : Nil
        finished = false
        stopped_by = nil.as(Exception?)
        @delivering = true
        begin
          tool_calls.each do |tool_call|
            result = execute_tool_with_callbacks(tool_call)
            next if result.is_a?(Paused)

            run_before_message
            add_tool_result_message(tool_call, result)
            record_tool_call_input(tool_call, nil)
          end
          finished = true
        rescue error : Exception
          stopped_by = error
          raise error
        ensure
          @delivering = false
          @tool_call_state.release(claimed, stopped_by, finished: finished)
        end
      end

      private def response_since_result?(tool_call : ToolCall) : Bool
        messages.reverse_each do |message|
          return false if message.tool_result? && message.tool_call_id == tool_call.id
          return true if message.role == "assistant" && !blank_response?(message)
        end
        false
      end

      private def result_arrived_after?(wait_call : ToolCall?) : Bool
        id = wait_call.try(&.id)
        start = messages.index(&.tool_calls.has_key?(id))
        return false unless start

        (start + 1...messages.size).any? do |index|
          message = messages[index]
          message.tool_result? && message.tool_call_id != id && !message.background?
        end
      end

      # Even a provider that accepts late results takes just one result
      # per call until the model has answered the first one.
      private def with_results_in_place(list : Array(Message)) : Array(Message)
        return list unless list.any?(&.background?)

        late_results = background_tool_calls?
        positions = {} of String? => Int32
        request = [] of Message
        list.each do |message|
          positions.clear if late_results && message.role == "assistant"
          in_place(message, request, positions)
        end
        request
      end

      private def in_place(message : Message, request : Array(Message), positions : Hash(String?, Int32)) : Nil
        if message.background?
          positions[message.tool_call_id] = request.size
        elsif message.tool_result? && (position = positions[message.tool_call_id]?)
          request[position] = message
          return
        end
        request << message
      end
    end
  end
end
