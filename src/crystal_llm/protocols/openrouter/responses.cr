# ported from lib/ruby_llm/protocols/openrouter/responses.rb @ ruby_llm 2.2.3
require "json"
require "../responses"

module CrystalLLM
  module Protocols
    module OpenRouter
      # OpenRouter's opt-in Responses endpoint and hosted tools.
      #
      # Divergence from ruby_llm: `parse_usage` is not overridden to add the
      # reported cost. `Protocols::Responses` reads it beside the usage with
      # `usage_reported_cost`, which asks `reported_cost` here.
      class Responses < Protocols::Responses
        SERVER_TOOL_ALIASES = begin
          aliases = CrystalLLM::Tools::ProviderTools::Aliases.new
          %w[web_search web_fetch datetime image_generation apply_patch shell].each do |name|
            aliases[name] = Support::JSONValue.object(tool: {type: "openrouter:#{name}"})
          end
          aliases["url_context"] = Support::JSONValue.object(tool: {type: "openrouter:web_fetch"})
          aliases["code_execution"] = Support::JSONValue.object(tool: {type: "openrouter:shell"})
          aliases["mcp"] = Protocols::Responses::SERVER_TOOL_ALIASES["mcp"]
          aliases
        end

        def server_tool_aliases : CrystalLLM::Tools::ProviderTools::Aliases?
          SERVER_TOOL_ALIASES
        end

        def document_urls? : Bool
          true
        end

        def parse_server_tool_use(response : JSON::Any | Hash(String, JSON::Any)) : Hash(String, Int64)
          usage = Support::JSONValue.dig?(response, "usage").try(&.as_h?) || {} of String => JSON::Any
          server_tool_use(usage).compact_map do |counter, count|
            Support::JSONValue.integer?(count).try { |requests| {counter, requests} }
          end.to_h
        end

        def build_chunk(data : Hash(String, JSON::Any)) : Chunk
          return super unless data["type"]?.try(&.as_s?) == "response.mcp_call_arguments.done"

          chunk server_tool_calls: [
            ServerToolCall.new(type: "mcp_call", id: Support::JSONValue.string?(data["item_id"]?),
              input: data["arguments"]?, raw: data),
          ]
        end

        private def provider_file_upload_options(attachment : Attachment) : Payload
          Payload.new
        end

        private def reported_cost(usage : Hash(String, JSON::Any)) : Float64?
          cost = Support::JSONValue.float?(usage["cost"]?)
          return nil unless cost

          if Support::JSONValue.truthy?(usage["is_byok"]?)
            cost += Support::JSONValue.float?(
              Support::JSONValue.dig?(usage, "cost_details", "upstream_inference_cost")) || 0.0
          end
          cost
        end
      end
    end
  end
end
