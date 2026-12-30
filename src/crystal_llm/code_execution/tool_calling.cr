# ported from lib/ruby_llm/code_execution/tool_calling.rb @ ruby_llm 2.3.0
require "json"

module CrystalLLM
  class CodeExecution < Tool
    # Lets the code of a `run_code` call use the chat's tools: describes
    # them to the model and runs the code as a Program.
    #
    # :nodoc:
    module ToolCalling
      TOOLS_NOTE = "A call returns the tool's result, as data when it is a JSON object or list, " \
                   "and raises ToolError when it fails. Make calls in parallel with threads or Promise.all. " \
                   "Results reach only the code, so print what you need. The program may run again from the " \
                   "top after the user answers a question, with the results it already had, so its calls must " \
                   "not depend on the time or on randomness it does not seed."

      # Every call runs on its own when the code may call a tool declared
      # with `Tool.exclusive`.
      #
      # :nodoc:
      def exclusive? : Bool
        @code_tools.call.each_value.any?(&.exclusive?)
      end

      # Returns whether a language the sandbox runs can call tools.
      #
      # :nodoc:
      def calls_tools? : Bool
        languages.any? { |language| Client.languages.includes?(language) }
      end

      private def with_program(language : Language, tool_call : ToolCall?, paused : Hash(String, JSON::Any)?,
                               & : Program? -> ToolResult) : ToolResult
        tools = @code_tools.call
        chat = @chat
        if tools.empty? || tool_call.nil? || chat.nil? || !Client.languages.includes?(language.name)
          return yield nil
        end

        program = Program.new(chat: chat, tool_call: tool_call, tools: tools, state: paused,
          progress: progress_listener)
        result = yield program
        program.halted? && result.is_a?(Tool::Content) ? Tool::Halt.new(result) : result
      end

      private def run_code(runner : Sandbox::Runner, language : Language, script : String, workspace : Workspace, *,
                           program : Program?, readable : Array(String),
                           directory : String = workspace.directory) : Sandbox::Result
        if program.nil?
          return run_in_sandbox(runner, language.command(script), workspace, readable: readable,
            directory: directory, output: progress_listener)
        end

        command = Client.command(language, script, workspace.source)
        program.run(workspace) do |bridge, output|
          run_in_sandbox(runner, command, workspace, readable: readable, directory: directory, output: output,
            writable: [workspace.requests], env: Client.env(bridge, program.seed))
        end
      end

      private def program_notes(program : Program?, result : Sandbox::Result) : Hash(String, JSON::Any)
        return {} of String => JSON::Any unless program

        program.report(result.timed_out? || result.exit_code != 0)
      end

      private def tools_note : String?
        tools = @code_tools.call
        callers = Client::EXAMPLES.select(languages).values
        return if tools.empty? || callers.empty?

        lines = tools.map { |name, tool| tool_line(name, tool) }
        (["Code can call the tools below, always through the tools object, which every program has: " \
          "#{callers.join("; ")}. Only code can call them.", TOOLS_NOTE] + lines).join(' ')
      end

      private def tool_line(name : String, tool : Tool) : String
        schema = (tool.parameters_schema || {} of String => JSON::Any).reject("strict", "additionalProperties")
        "<tool call=\"tools.#{name}\" arguments=#{schema.to_json}>#{tool.description}</tool>"
      end
    end
  end
end
