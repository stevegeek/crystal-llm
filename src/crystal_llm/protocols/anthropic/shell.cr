# ported from lib/ruby_llm/protocols/anthropic/shell.rb @ ruby_llm 2.3.0
require "json"

module CrystalLLM
  module Protocols
    class Anthropic < Protocol
      # The bash tool. When the chat runs code and has no tool of its own
      # named bash, each bash call becomes a shell run of the chat's code
      # execution tool.
      module Shell
        BASH = "bash"

        # A restart has no command: every run starts a new shell.
        def bash_tool_call(call : ToolCall, tools : Hash(String, Tool)) : ToolCall?
          return unless call.name == BASH && call.namespace.nil?
          return if tools.has_key?(BASH) || !tools.has_key?(CodeExecution.tool_name)

          restart = Support::JSONValue.truthy?(call.arguments["restart"]?)
          code = restart ? JSON::Any.new("true") : call.arguments["command"]? || JSON::Any.new(nil)
          ToolCall.new(id: call.id, provider_call_id: call.provider_call_id, name: CodeExecution.tool_name,
            arguments: {"language" => JSON::Any.new("shell"), "code" => code})
        end
      end
    end
  end
end
