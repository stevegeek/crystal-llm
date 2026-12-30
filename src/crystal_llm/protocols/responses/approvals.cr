# ported from lib/ruby_llm/protocols/responses/approvals.rb @ ruby_llm 2.3.0
require "json"

module CrystalLLM
  module Protocols
    class Responses < ChatCompletions
      # Approval requests and decisions for provider-managed tools.
      module Approvals
        def render_tool_approval_response(tool_call : ToolCall, *, approved : Bool, note : String? = nil) : JSON::Any
          json_value([compact(json(type: "mcp_approval_response", approval_request_id: tool_call.provider_call_id,
            approve: approved, reason: note))])
        end

        def parse_tool_approvals(output : Array(JSON::Any), *, response : Transport::Response? = nil,
                                 finish_reason : String? = nil) : Hash(ToolCall::Collection::Key, ToolCall)
          calls = output.compact_map do |item|
            next unless Chat.item_type(item) == "mcp_approval_request"

            arguments = ToolCall.parse_arguments(item["arguments"]?, response: response, finish_reason: finish_reason)
            ToolCall.new(**arguments, provider_call_id: item["id"].as_s, name: item["name"].as_s, remote: true)
          end
          ToolCall.index(calls, by: "provider_call_id")
        end

        def parse_pending_tool_calls(output : Array(JSON::Any), *, response : Transport::Response? = nil,
                                     finish_reason : String? = nil) : Hash(ToolCall::Collection::Key, ToolCall)?
          function_calls = parse_function_calls(output, response: response, finish_reason: finish_reason)
          calls = (function_calls.try(&.values) || [] of ToolCall) +
                  parse_tool_approvals(output, response: response, finish_reason: finish_reason).values +
                  parse_computer_calls(output) + parse_shell_calls(output) + parse_patch_calls(output)
          ToolCall.index(calls, by: "provider_call_id") unless calls.empty?
        end
      end
    end
  end
end
