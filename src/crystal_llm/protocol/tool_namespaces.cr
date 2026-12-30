# ported from lib/ruby_llm/protocol/tool_namespaces.rb @ ruby_llm 2.3.0
module CrystalLLM
  class Protocol
    # How a protocol carries `Tool.namespace`. A namespace the API has no
    # native form for is folded into the function name, `namespace_name`,
    # and the calls that come back under that name are mapped back onto the
    # namespace and the tool's own name.
    #
    # ruby_llm prepends this module so that it wraps `complete`, `render`,
    # and `count_tokens`. Crystal has no `prepend`: Protocol's own `complete`,
    # `render`, and `count_tokens` call `flatten_message`, `flatten_tools`,
    # and `restore_tool_namespaces` themselves, so a subclass that overrides
    # one of them and calls `super` gets the same wrapping.
    module ToolNamespaces
      # Raises for a forced tool choice that names a namespaced tool, for
      # protocols whose tool choice cannot name one.
      #
      # :nodoc:
      def self.validate_tool_choice(tools : Hash(String, Tool), choice : String | Symbol | Nil) : Nil
        return unless choice && tools[choice.to_s]?.try(&.namespace)

        raise Error.new("The namespaced tool #{choice} cannot be forced; use choice: :required instead")
      end

      # Returns the error a call answers with when an earlier call of its
      # namespace in the same response failed, or nil when the API runs
      # each call on its own. Protocols whose client toolsets run a
      # response's calls in order and stop at the first failure override
      # this.
      def skipped_tool_call_error(tool_call : ToolCall) : String?
        nil
      end

      # Returns whether *tool_call* of the assistant message *response* runs
      # even after an earlier call of its ordered namespace failed, for a call
      # that closes the sequence.
      #
      # :nodoc:
      def closes_tool_sequence?(tool_call : ToolCall, response : Message) : Bool
        false
      end

      # Returns *message* with the calls of a provider's native tool turned
      # into calls of the chat's tool that runs them, for protocols whose
      # native tools a CrystalLLM tool executes.
      #
      # :nodoc:
      def route_native_tool_calls(message : Message, tools : Hash(String, Tool)) : Message
        message
      end

      # :nodoc:
      def native_tool_namespace?(namespace : String) : Bool
        false
      end

      # Returns whether *call* came back under a namespace the API's own tool
      # search put a deferred function in, rather than one *tools* declare.
      # Protocols whose tool search does that override this.
      #
      # :nodoc:
      def searched_tool_namespace?(call : ToolCall, tools : Hash(String, Tool)) : Bool
        false
      end

      private def flatten_tools(tools : Hash(String, Tool)) : Hash(String, Tool)
        tools.transform_values { |tool| flattened?(tool) ? Tool::Flattened.wrap(tool) : tool }
      end

      private def flatten_messages(messages : Array(Message)) : Array(Message)
        messages.map { |message| flatten_message(message) }
      end

      private def restore_tool_namespaces(message : Message, tools : Hash(String, Tool)) : Message
        return message unless message.tool_call?

        message.with_tool_calls(message.tool_calls.transform_values { |call| restore_tool_namespace(call, tools) })
      end

      private def restore_tool_namespace(call : ToolCall, tools : Hash(String, Tool)) : ToolCall
        if call.namespace.nil?
          tool = tools[call.name]?
          tool && flattened?(tool) ? restore_tool_call(call, tool) : call
        elsif searched_tool_namespace?(call, tools)
          rebuild_tool_call(call, name: call.name, namespace: nil)
        else
          call
        end
      end

      private def flattened?(tool_or_call : Tool | ToolCall) : Bool
        namespace = tool_or_call.namespace
        !namespace.nil? && !native_tool_namespace?(namespace)
      end

      private def flatten_message(message : Message) : Message
        return message unless message.tool_calls.any? { |call| flattened?(call) }

        message.with_tool_calls(message.tool_calls.transform_values { |call| flatten_tool_call(call) })
      end

      private def flatten_tool_call(call : ToolCall) : ToolCall
        return call unless flattened?(call)

        rebuild_tool_call(call, name: call.qualified_name, namespace: nil)
      end

      private def restore_tool_call(call : ToolCall, tool : Tool) : ToolCall
        rebuild_tool_call(call, name: tool.name, namespace: tool.namespace)
      end

      # `ToolCall#provider_call_id` falls back to the id, so the copy reads
      # the same whether or not the provider gave one.
      private def rebuild_tool_call(call : ToolCall, *, name : String, namespace : String?) : ToolCall
        ToolCall.new(id: call.id, provider_call_id: call.provider_call_id, name: name, namespace: namespace,
          arguments: call.arguments_fragment || call.arguments, malformed_arguments: call.malformed_arguments,
          thought_signature: call.thought_signature, remote: call.remote?)
      end
    end
  end
end
