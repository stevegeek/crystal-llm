# ported from lib/ruby_llm/protocols/cohere/tools.rb @ ruby_llm 2.3.0
require "json"

module CrystalLLM
  module Protocols
    class Cohere < Protocol
      # Tools methods of the Cohere v2 API integration.
      #
      # Divergences from ruby_llm:
      # - The module is both included in the protocol and called directly
      #   (`Tools.function_for(tool)`), as ruby_llm's `module_function` allows.
      # - A tool choice is the String "auto", "none", or "required".
      # - `parse_tool_calls` returns the calls keyed for `ToolCall::Collection`.
      module Tools
        extend self

        EMPTY_PARAMETERS_SCHEMA = {
          "type"       => JSON::Any.new("object"),
          "properties" => JSON::Any.new({} of String => JSON::Any),
          "required"   => JSON::Any.new([] of JSON::Any),
        }

        def function_for(tool : Tool) : Hash(String, JSON::Any)
          function = Support::JSONValue.compact(Support::JSONValue.object(
            name: tool.name,
            description: tool.description,
            parameters: parameters_schema_for(tool)
          ))
          definition = Support::JSONValue.object(type: "function", function: function)

          return definition if tool.provider_options.empty?

          Support::Utils.deep_merge(definition, tool.provider_options)
        end

        # Cohere takes plain JSON Schema here and controls strictness with the
        # request's own strict_tools flag, so the OpenAI strict keyword goes.
        def parameters_schema_for(tool : Tool) : Hash(String, JSON::Any)
          schema = tool.parameters_schema ||
                   Tool::SchemaDefinition.from_parameters(tool.declared_parameters).try(&.json_schema)
          return EMPTY_PARAMETERS_SCHEMA unless schema

          schema = Support::Utils.deep_dup(schema)
          schema.delete("strict")
          schema
        end

        # Cohere only forces tool use on or off; it cannot pin a named tool.
        def build_tool_choice(choice : JSON::Any | String | Symbol | Nil) : String?
          name = choice.is_a?(JSON::Any) ? Support::JSONValue.string?(choice) : choice.try(&.to_s)
          case name
          when nil, "auto" then nil
          when "none"      then "NONE"
          when "required"  then "REQUIRED"
          else
            raise ArgumentError.new("Cohere tool choice accepts :auto, :required, or :none, got :#{name}")
          end
        end

        def render_tool_calls(tool_calls : Enumerable(ToolCall)) : Array(JSON::Any)
          tool_calls.map do |tool_call|
            Support::JSONValue.any({
              id:       tool_call.provider_call_id,
              type:     "function",
              function: {
                name:      tool_call.name,
                arguments: tool_call.arguments.to_json,
              },
            })
          end
        end

        def render_tool_result(msg : Message) : Hash(String, JSON::Any)
          Support::JSONValue.object(
            role: "tool",
            tool_call_id: msg.provider_call_id,
            content: render_tool_result_content(msg)
          )
        end

        def supported_message_attachment?(message : Message, attachment : Attachment) : Bool
          message.role == "tool" ? attachment.text? : supported_attachment?(attachment)
        end

        # Called on the module, the attachments Cohere takes are `Media`'s.
        #
        # :nodoc:
        def self.supported_attachment?(attachment : Attachment) : Bool
          Media.supported_attachment?(attachment)
        end

        # Search results become document content blocks, the shape Cohere
        # cites tool output against. A tool that attaches files sends its
        # text and each attachment as blocks, so the model reads what the
        # tool fetched rather than only the sentence describing it.
        def render_tool_result_content(msg : Message) : String | Array(JSON::Any)
          search_results = SearchResults.from_content(msg.content)
          return document_blocks(search_results) if search_results
          return msg.content.to_s if msg.attachments.empty?

          [JSON::Any.new(Media.render_text(msg.content.to_s))] + msg.attachments.map do |attachment|
            unless supported_message_attachment?(msg, attachment)
              raise UnsupportedAttachmentError.new(attachment.mime_type)
            end

            JSON::Any.new(Media.render_text(attachment.for_llm))
          end
        end

        def document_blocks(search_results : SearchResults) : Array(JSON::Any)
          search_results.results.map_with_index do |result, index|
            id = Support::JSONValue.presence(result["source_id"]?) || Support::JSONValue.presence(result["url"]?) ||
                 JSON::Any.new("tool:#{index}")
            Support::JSONValue.any({
              type:     "document",
              document: {
                id:   id,
                data: Support::JSONValue.compact(
                  Support::JSONValue.object(title: result["title"]?, text: result["text"]?, url: result["url"]?)),
              },
            })
          end
        end

        def parse_tool_calls(tool_calls : JSON::Any?, *, response : Transport::Response? = nil,
                             finish_reason : String? = nil) : Hash(ToolCall::Collection::Key, ToolCall)?
          list = tool_calls.try(&.as_a?)
          return nil if list.nil? || list.empty?

          ToolCall.index(list.map do |tool_call|
            ToolCall.new(
              **ToolCall.parse_arguments(Support::JSONValue.dig?(tool_call, "function", "arguments"),
                response: response, finish_reason: finish_reason),
              provider_call_id: Support::JSONValue.string?(Support::JSONValue.dig?(tool_call, "id")),
              name: Support::JSONValue.string?(Support::JSONValue.dig?(tool_call, "function", "name"))
            )
          end, by: "provider_call_id")
        end
      end
    end
  end
end
