# ported from lib/ruby_llm/chat/code_tools.rb @ ruby_llm 2.3.0
module CrystalLLM
  class Chat
    # The tools the model calls from the code it writes, chosen with
    # `with_code_execution(tools:)`. The protocol gets their names with the
    # request's tool preferences and declares them for the code, or raises
    # when its API runs no such code. The chat runs each call the code makes
    # as it runs any other.
    #
    # A Chat mixin, which reads the tools, the tool preferences, the code
    # execution options, and the tool call state of the class that includes
    # it.
    #
    # :nodoc:
    module CodeTools
      # What a program's finished call goes to: the call, its outcome, and
      # the error it raised.
      alias ProgramCallDone = Proc(CodeExecution::ProgramCall, ToolOutcome?, Exception?, Nil)

      def program_waiting? : Bool
        @provider.program_waiting?(messages, model: @model, protocol: @protocol)
      end

      # Returns the tools programs in the chat's sandbox call, by the names
      # code uses for them.
      def program_tools : Hash(String, Tool)
        named = {} of String => Tool
        return named if native_code_tools?

        names = code_tool_names
        tools.each do |name, tool|
          next unless names.includes?(name)

          identifier = name.gsub(/[^A-Za-z0-9_]/, "_")
          raise ArgumentError.new("Two tools are named #{identifier} in code") if named.has_key?(identifier)

          named[identifier] = tool
        end
        named
      end

      # Returns true when *call* may run, false when it was denied, and nil
      # when it waits for a person. A person may have changed the arguments
      # of an *approved* call, so its tool can still deny it.
      def program_call_decision(call : ToolCall, tool : Tool, *, approved : Bool) : Bool?
        return true unless tool.requires_approval?(call)

        resolver = tool.approval_resolver
        decision = resolver.try(&.call(call))
        return decision unless decision.nil?

        true if approved || (resolver.nil? && remembered_tool?(call))
      end

      # Yields a Proc that runs a call a program made as the chat runs any
      # other: beside the others when the chat runs calls concurrently, and
      # otherwise at once, in this fiber. *done* gets each call, its outcome,
      # and the error it raised.
      def with_program_calls(done : ProgramCallDone, & : Proc(CodeExecution::ProgramCall, Nil) ->) : Nil
        mode = concurrency
        unless mode && @tool_call_state.concurrent?
          yield Proc(CodeExecution::ProgramCall, Nil).new { |call| done.call(call, *program_call_outcome(call)) }
          return
        end

        finished = Proc(ToolConcurrency::Result(ToolOutcome), Nil).new do |result|
          error = result.error
          done.call(result.tool_call.as(CodeExecution::ProgramCall), error ? nil : result.value, error)
        end
        ToolConcurrency.open(mode, done: finished, config: @config) do |start|
          run = Proc(ToolCall, ToolOutcome).new { |call| run_program_call(call) }
          yield Proc(CodeExecution::ProgramCall, Nil).new { |call| start.call(call, run) }
        end
      end

      # Returns how many calls of a program may run at once, or nil for no
      # limit.
      def program_workers : Int32?
        @tool_workers
      end

      def program_task(call : CodeExecution::ProgramCall) : Task
        task_for(call, call.input || {} of String => JSON::Any)
      end

      def cancel_program_call(call : CodeExecution::ProgramCall) : Nil
        cancel_task(call, call.input || {} of String => JSON::Any)
      end

      def save_program(tool_call : ToolCall, state : Hash(String, JSON::Any)) : Nil
        record_tool_call_input(tool_call, state)
      end

      private def program_call_outcome(call : CodeExecution::ProgramCall) : {ToolOutcome?, Exception?}
        {run_program_call(call), nil}
      rescue error : Exception
        {nil, error}
      end

      private def run_program_call(call : ToolCall) : ToolOutcome
        raise_if_cancelled!
        @callbacks.before_tool_call.each(&.call(call))
        result = run_around_tool_call(call) { execute_tool(call) }
        return result if result.is_a?(Paused)

        content = result.is_a?(Tool::Halt) ? result.content : result
        @callbacks.after_tool_result.each(&.call(content)) if content.is_a?(Tool::Content)
        result
      end

      private def native_code_tools? : Bool
        options = @code_execution
        options.is_a?(CodeExecution::Options) && options.native == true
      end

      private def request_tool_prefs : Hash(String, JSON::Any)
        names = code_tool_names
        return tool_prefs_without(names) unless native_code_tools?

        names.empty? ? @tool_prefs : @tool_prefs.merge({"code" => Support::JSONValue.from(names)})
      end

      private def tool_prefs_without(names : Array(String)) : Hash(String, JSON::Any)
        choice = tool_choice
        return @tool_prefs if choice.nil? || TOOL_CHOICE_MODES.includes?(choice) || !names.includes?(choice)

        raise ArgumentError.new(
          "Only code can call #{choice}, so it cannot be the tool choice. Choose run_code instead")
      end

      # Tools the code in the chat's sandbox calls are described with
      # `run_code`, so the model cannot also call them itself.
      private def without_program_tools(offered : Hash(String, Tool)) : Hash(String, Tool)
        return offered if native_code_tools?

        names = code_tool_names
        offered.reject { |name, _| names.includes?(name) }
      end

      private def code_tool_selection : Bool | Array(CodeExecution::Options::CodeTool) | Nil
        options = @code_execution
        return unless options.is_a?(CodeExecution::Options)

        selection = options.tools
        return unless selection

        selection if native_code_tools? || @code_execution_tool.try(&.calls_tools?)
      end

      private def code_tool_names : Array(String)
        selection = code_tool_selection
        return [] of String unless selection

        offered = native_code_tools? ? request_tools : tools
        names = selection.is_a?(Array) ? selected_tool_names(selection) : approval_free_tool_names(offered)
        unknown = names - offered.keys
        raise ArgumentError.new("The chat has no tools named #{unknown.join(", ")}") if unknown.any?

        names
      end

      private def approval_free_tool_names(offered : Hash(String, Tool)) : Array(String)
        registered = tools
        built_in = [@code_execution_tool, @skill_loader, tool_search_tool] of Tool?
        built_in.concat(@file_tools)
        {% if @type.has_method?(:wait_tool) %} built_in << wait_tool {% end %}
        names = offered.keys - built_in.compact.map(&.qualified_name)
        names -= deferred_tool_names unless native_code_tools?
        names.select do |name|
          tool = registered[name]
          tool.approval_free? && !(tool.responds_to?(:background?) && tool.background?)
        end
      end

      # The approval question of a program's call that *decision*, a
      # Question, its call, or its id, is about.
      private def program_approval(decision : Question | ToolCall | String) : Question?
        return (decision if decision.nested_approval?) if decision.is_a?(Question)

        id = decision.is_a?(ToolCall) ? decision.id.to_s : decision
        return unless id.includes?('/')

        pending_questions.find { |question| question.nested_approval? && question.id == id }
      end

      private def approve_program_call(decision : Question | ToolCall | String, question : Question, *,
                                       remember : Bool, arguments : Hash(String, JSON::Any)?) : self
        response = question.approval_response(remember: remember, arguments: arguments)
        recorded = record_answer(question, response)
        decision.respond(response) if recorded && decision.is_a?(Question)
        self
      end

      # A `Tool.requires_approval` block may decide without the question.
      private def decided_in_program?(request : Hash(String, JSON::Any)) : Bool
        return false unless request["call"]? &&
                            Support::JSONValue.dig?(request, "params", "mode").try(&.as_s?) == Question::APPROVAL

        call = Question.from_h(request).tool_call
        return false unless call

        resolver = tool_for(call).try(&.approval_resolver)
        !resolver.nil? && !resolver.call(call).nil?
      end

      private def selected_tool_names(selection : Array(CodeExecution::Options::CodeTool)) : Array(String)
        selection.map do |tool|
          case tool
          in String     then tool
          in Tool       then tool.qualified_name
          in Tool.class then normalize_tool_choice(tool)
          end
        end
      end

      # Whether the model has read a skill an MCP server serves.
      private def served_skill_loaded? : Bool
        loader = @skill_loader
        loader.responds_to?(:served_loaded?) ? loader.served_loaded?(messages) : false
      end
    end
  end
end
