# ported from lib/ruby_llm/protocols/gpustack/responses.rb @ ruby_llm 2.3.0
require "json"
require "../responses"

module CrystalLLM
  module Protocols
    module GPUStack
      # vLLM Responses with MCP servers configured on the deployment.
      class Responses < Protocols::Responses
        MCP_LABELS  = %w[web_search_preview code_interpreter container]
        MCP_ALIASES = {
          "web_search"     => {"web_search_preview", ["search"]},
          "web_fetch"      => {"web_search_preview", ["open"]},
          "code_execution" => {"code_interpreter", nil},
        }
        SERVER_TOOL_ALIASES = begin
          aliases = CrystalLLM::Tools::ProviderTools::Aliases.new
          MCP_ALIASES.each do |name, (label, tools)|
            aliases[name] = ->(options : Hash(String, JSON::Any)) do
              render_mcp_alias(options, label: label, tools: tools)
            end
          end
          aliases["mcp"] = Protocols::Responses::SERVER_TOOL_ALIASES["mcp"]
          aliases
        end

        # :nodoc:
        def self.render_mcp_alias(options : Hash(String, JSON::Any), *, label : String,
                                  tools : Array(String)?) : Hash(String, JSON::Any)
          unless (options.keys - ["require_approval"]).empty?
            raise ArgumentError.new(
              "GPUStack server tool aliases accept only require_approval; use mcp for custom filters")
          end

          tool = {"type" => JSON::Any.new("mcp"), "server_label" => JSON::Any.new(label)}.merge(options)
          tool["allowed_tools"] = Support::JSONValue.from(tools) if tools
          {"tool" => JSON::Any.new(tool)}
        end

        def server_tool_aliases : CrystalLLM::Tools::ProviderTools::Aliases?
          SERVER_TOOL_ALIASES
        end

        def render_assistant_items(message : Message) : Array(JSON::Any)
          super.flat_map do |item|
            type = Support::JSONValue.string?(Support::JSONValue.dig?(item, "type"))
            next [item] unless type && !Protocols::Responses::Chat::CLIENT_OUTPUT_ITEM_TYPES.includes?(type)

            render_server_tool_history(item.as_h)
          end
        end

        def parse_reasoning_summary(output : Array(JSON::Any)) : String?
          summary = super
          return summary unless summary.to_s.empty?

          text = output.select { |item| Chat.item_type(item) == "reasoning" }
            .flat_map { |item| item["content"]?.try(&.as_a?) || [] of JSON::Any }
            .compact_map { |part| Support::JSONValue.string?(part.as_h?.try(&.["text"]?)) }.join
          text unless text.empty?
        end

        private def merge_server_tool_entries(payload : Payload, entries : Array(JSON::Any)) : Nil
          tools = entries.map(&.clone)
          tools.each do |tool|
            fields = tool.as_h?
            next unless fields && fields["type"]?.try(&.as_s?) == "mcp"

            validate_mcp_tool(fields)
          end
          super(payload, merge_mcp_filters(tools))
        end

        private def merge_mcp_filters(tools : Array(JSON::Any)) : Array(JSON::Any)
          merged = [] of JSON::Any
          tools.each do |tool|
            existing = merged.find do |entry|
              mcp_tool?(entry) && Support::JSONValue.dig?(entry, "server_label") ==
                Support::JSONValue.dig?(tool, "server_label")
            end
            if !mcp_tool?(tool) || existing.nil?
              merged << tool
            elsif existing != tool
              merge_mcp_filter(existing.as_h, tool.as_h)
            end
          end
          merged
        end

        private def mcp_tool?(tool : JSON::Any) : Bool
          Support::JSONValue.string?(Support::JSONValue.dig?(tool, "type")) == "mcp"
        end

        private def merge_mcp_filter(existing : Hash(String, JSON::Any), tool : Hash(String, JSON::Any)) : Nil
          filters = [existing["allowed_tools"]?, tool["allowed_tools"]?].map { |filter| filter.try(&.as_a?) }
          compatible = existing.reject("allowed_tools") == tool.reject("allowed_tools")
          names = filters.compact
          unless compatible && names.size == 2 && names.none?(&.includes?(JSON::Any.new("*")))
            raise ArgumentError.new(
              "Combine GPUStack MCP settings for each server in one entry with explicit tool names")
          end

          existing["allowed_tools"] = JSON::Any.new(names[0] | names[1])
        end

        private def render_server_tool_history(item : Hash(String, JSON::Any)) : Array(JSON::Any)
          output = item["output"]?
          if item["type"]?.try(&.as_s?) == "mcp_call" && Support::JSONValue.truthy?(item["name"]?) &&
             Support::JSONValue.truthy?(item["id"]?) && output && !output.raw.nil?
            [json_value({type: "function_call", call_id: item["id"], name: item["name"],
                         arguments: item["arguments"]?}),
             json_value({type: "function_call_output", call_id: item["id"], output: output.as_s? || output.to_json})]
          else
            [json_value({role: "assistant", content: [{type: "output_text", text: item.to_json}]})]
          end
        end

        private def validate_mcp_tool(tool : Hash(String, JSON::Any)) : Nil
          unless Support::JSONValue.string?(tool["require_approval"]?) == "never"
            raise ArgumentError.new(
              "GPUStack MCP requires explicit require_approval: 'never'; vLLM has no approval events")
          end
          if %w[server_url connector_id authorization].any? { |key| Support::JSONValue.truthy?(tool[key]?) }
            raise ArgumentError.new(
              "GPUStack MCP uses servers configured on vLLM, not per-request URLs or connectors")
          end
          unless MCP_LABELS.includes?(Support::JSONValue.string?(tool["server_label"]?))
            raise ArgumentError.new(
              "GPUStack MCP name must match a configured vLLM label: #{MCP_LABELS.join(", ")}")
          end
          filter = tool["allowed_tools"]?.try(&.as_h?)
          return unless filter && Support::JSONValue.truthy?(filter["read_only"]?)

          raise ArgumentError.new("vLLM filters MCP tools by name, not by read_only; use allowed_tools: [name]")
        end
      end
    end
  end
end
