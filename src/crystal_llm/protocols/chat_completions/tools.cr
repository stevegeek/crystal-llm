# ported from lib/ruby_llm/protocols/chat_completions/tools.rb @ ruby_llm 2.3.0
require "json"
require "uuid"

module CrystalLLM
  module Protocols
    class ChatCompletions < Protocol
      # Tools methods of the OpenAI API integration.
      #
      # Divergences from ruby_llm:
      # - The module is both included in the protocol and called directly
      #   (`Tools.build_tool_choice(choice)`), as ruby_llm's `module_function`
      #   allows.
      # - A tool choice is the String "auto", "none", or "required", or the
      #   name of a tool.
      # - `parse_tool_calls` returns the calls keyed for
      #   `ToolCall::Collection`; with `parse_arguments: false` a call keeps
      #   its argument text as `ToolCall#arguments_fragment`.
      module Tools
        extend self

        EMPTY_PARAMETERS_SCHEMA = {
          "type"                 => JSON::Any.new("object"),
          "properties"           => JSON::Any.new({} of String => JSON::Any),
          "required"             => JSON::Any.new([] of JSON::Any),
          "additionalProperties" => JSON::Any.new(false),
          "strict"               => JSON::Any.new(true),
        }

        def parameters_schema_for(tool : Tool) : Hash(String, JSON::Any)
          tool.parameters_schema ||
            schema_from_parameters(tool.declared_parameters)
        end

        def schema_from_parameters(parameters : Hash(String, Parameter)?) : Hash(String, JSON::Any)
          schema_definition = Tool::SchemaDefinition.from_parameters(parameters)
          schema_definition.try(&.json_schema) || EMPTY_PARAMETERS_SCHEMA
        end

        def tool_for(tool : Tool) : Hash(String, JSON::Any)
          parameters_schema = parameters_schema_for(tool)

          definition = Support::JSONValue.object(
            type: "function",
            function: {
              name:        tool.name,
              description: tool.description,
              parameters:  parameters_schema,
            }
          )

          return definition if tool.provider_options.empty?

          Support::Utils.deep_merge(definition, tool.provider_options)
        end

        def render_tool_calls(tool_calls : Enumerable(ToolCall)?) : Array(JSON::Any)?
          return nil if tool_calls.nil? || tool_calls.empty?

          tool_calls.map do |tool_call|
            call = Support::JSONValue.object(
              id: tool_call.provider_call_id,
              type: "function",
              function: {
                name:      tool_call.name,
                arguments: tool_call.arguments.to_json,
              }
            )
            if signature = tool_call.thought_signature
              call["extra_content"] = Support::JSONValue.any({google: {thought_signature: signature}})
            end
            JSON::Any.new(call)
          end
        end

        # Streaming deltas key by index so id-less argument fragments find
        # their call even when a delta batches or interleaves several calls;
        # complete responses key by id, which tool results join on.
        def parse_tool_calls(tool_calls : JSON::Any?, *, parse_arguments : Bool = true,
                             response : Transport::Response? = nil, finish_reason : String? = nil,
                             stream_keys : Bool = false) : Hash(ToolCall::Collection::Key, ToolCall)?
          list = tool_calls.try(&.as_a?)
          return nil if list.nil? || list.empty?

          calls = list.map do |call|
            call = with_call_id(call) unless stream_keys
            key = Support::JSONValue.presence(call["index"]?) || Support::JSONValue.presence(call["id"]?)
            {tool_call_key(key), parse_tool_call(call, parse_arguments: parse_arguments, response: response,
              finish_reason: finish_reason)}
          end
          stream_keys ? calls.to_h : ToolCall.index(calls.map(&.last), by: "provider_call_id")
        end

        def with_call_id(call : JSON::Any) : JSON::Any
          return call unless Support::JSONValue.string?(call["id"]?).to_s.empty?

          JSON::Any.new(call.as_h.merge({"id" => JSON::Any.new(UUID.random.to_s)}))
        end

        def parse_tool_call(call : JSON::Any, *, parse_arguments : Bool, response : Transport::Response?,
                            finish_reason : String?) : ToolCall
          arguments = Support::JSONValue.dig?(call, "function", "arguments")
          id = Support::JSONValue.string?(call["id"]?)
          name = Support::JSONValue.string?(Support::JSONValue.dig?(call, "function", "name"))
          thought_signature = parse_tool_call_thought_signature(call)
          unless parse_arguments
            return ToolCall.new(provider_call_id: id, name: name, arguments: arguments.try(&.as_s?) || arguments,
              thought_signature: thought_signature)
          end

          ToolCall.new(**ToolCall.parse_arguments(arguments, response: response, finish_reason: finish_reason),
            provider_call_id: id, name: name, thought_signature: thought_signature)
        end

        def build_tool_choice(tool_choice : JSON::Any | String | Symbol) : JSON::Any
          name = tool_choice.is_a?(JSON::Any) ? Support::JSONValue.string?(tool_choice) : tool_choice.to_s
          case name
          when "auto", "none", "required"
            JSON::Any.new(name)
          else
            Support::JSONValue.any({type: "function", function: {name: name}})
          end
        end

        def parse_tool_call_thought_signature(tool_call : JSON::Any) : String?
          Support::JSONValue.dig?(tool_call, "extra_content", "google", "thought_signature").try(&.as_s?)
        end

        private def tool_call_key(key : JSON::Any?) : ToolCall::Collection::Key
          case raw = key.try(&.raw)
          when String, Int64 then raw
          when Nil           then nil
          else                    raw.to_s
          end
        end
      end
    end
  end
end
