# ported from lib/ruby_llm/chat/tool_sequences.rb @ ruby_llm 2.3.0
module CrystalLLM
  class Chat
    # Tool lookup by namespace and the ordered batches of client toolsets.
    # When the provider runs a namespace's calls in one response in order,
    # each call waits for the ones before it, and once one fails the rest
    # are answered with the provider's skipped-call error instead of
    # running.
    #
    # A Chat mixin: besides its own methods it reads these members of the
    # class that includes it.
    #
    # - `tools : Hash(String, Tool)`, the chat's tools by qualified name
    # - `messages : Array(Message)`, the transcript
    # - `@provider : Provider`, `@model : Model`, and
    #   `@protocol : String | Symbol | Nil`, the protocol the chat asked for
    # - `input_pending?(call : ToolCall) : Bool`, whether the call waits on
    #   an answer to a question
    # - `execution_decision(call : ToolCall) : Bool?`, whether the call may
    #   run: true, false when it was declined, nil while its approval is
    #   pending
    # - `offered_tool_search(call : ToolCall) : Tool?`, the `tool_search`
    #   tool a call names although the current model does not get it
    #
    # :nodoc:
    module ToolSequences
      private def tool_for(call : ToolCall) : Tool?
        tool = tools[call.qualified_name]? || offered_tool_search(call)
        tool if tool && tool.namespace == call.namespace && tool.name == call.name
      end

      # Splits the pending calls, by id, into the ones that run now and the
      # ones that were declined. A call that waits, on an approval or on an
      # answer, is in neither.
      private def partition_tool_sequences(pending : Hash(K, ToolCall)) : {Hash(K, ToolCall), Hash(K, ToolCall)} forall K
        executable = {} of K => ToolCall
        denied = {} of K => ToolCall
        pending.each do |id, call|
          decision = if skipped_result(call)
                       true
                     elsif !input_pending?(call)
                       execution_decision(call)
                     end
          next if decision.nil?

          (decision ? executable : denied)[id] = call
        end
        {executable, denied}
      end

      private def ordered?(call : ToolCall) : Bool
        !skipped_tool_call_error(call).nil?
      end

      private def skipped_result(call : ToolCall) : Hash(String, JSON::Any)?
        error = skipped_tool_call_error(call)
        {"error" => JSON::Any.new(error)} if error && sequence_failed?(call) && !closes_tool_sequence?(call)
      end

      private def closes_tool_sequence?(call : ToolCall, response : Message? = response_for(call)) : Bool
        return false unless response

        @provider.closes_tool_sequence?(call, response, model: @model, protocol: @protocol)
      end

      private def response_for(call : ToolCall) : Message?
        messages.reverse_each.find(&.tool_calls.has_key?(call.id))
      end

      private def skipped_tool_call_error(call : ToolCall) : String?
        @provider.skipped_tool_call_error(call, model: @model, protocol: @protocol)
      end

      private def sequence_blocked?(call : ToolCall) : Bool
        earlier_sequence_calls(call).any? { |candidate| tool_result_for(candidate).nil? }
      end

      # An exclusive call waits for the calls before it, and the calls after
      # it wait for it, also across rounds: a call held back by one that
      # waits on an approval or a Task stays pending. Calls in *running* run
      # in this round, in order, so they hold nothing back.
      private def exclusive_blocked?(call : ToolCall, running = nil) : Bool
        response = response_for(call)
        return false unless response

        exclusive = exclusive_call?(call)
        response.tool_calls.values.take_while { |candidate| candidate.id != call.id }.any? do |earlier|
          (exclusive || exclusive_call?(earlier)) && !(running && running.has_key?(earlier.id)) &&
            tool_result_for(earlier).nil?
        end
      end

      private def exclusive_call?(call : ToolCall) : Bool
        !call.remote? && tool_for(call).try(&.exclusive?) == true
      end

      private def sequence_failed?(call : ToolCall) : Bool
        earlier_sequence_calls(call).any? { |candidate| !tool_result_for(candidate).try(&.tool_error_message).nil? }
      end

      private def earlier_sequence_calls(call : ToolCall) : Array(ToolCall)
        return [] of ToolCall unless ordered?(call)

        response = response_for(call)
        return [] of ToolCall unless response

        response.tool_calls.values.take_while { |candidate| candidate.id != call.id }
          .select { |candidate| candidate.namespace == call.namespace }
      end

      private def tool_result_for(call : ToolCall) : Message?
        messages.reverse_each.find { |message| message.tool_result? && message.tool_call_id == call.id }
      end
    end
  end
end
