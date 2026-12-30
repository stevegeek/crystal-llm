# ported from lib/ruby_llm/protocols/mistral/conversations/request_shapes.rb @ ruby_llm 2.3.0
require "json"

module CrystalLLM
  module Protocols
    module Mistral
      class Conversations < ChatCompletions
        # Describes Conversations requests as RequestShape objects. Each
        # input entry is a turn, messages carry Chat Completions content, and
        # a function result answers its call by id.
        module RequestShapes
          def parse_request_shape(payload : Payload) : RequestShape?
            inputs = payload["inputs"]?.try(&.as_a?)
            return unless inputs

            turns = inputs.map_with_index { |entry, index| shape_conversation_turn(shape_hash(entry), index) }
            shape_request(turns, payload: payload, instructions: shape_instructions(payload["instructions"]?),
              tool_names: shape_list(payload["tools"]?).map { |tool| shape_function_name(tool) },
              thinking_settings: shape_settings(payload["completion_args"]?, "reasoning_effort"))
          end

          private def shape_conversation_turn(entry : Hash(String, JSON::Any),
                                              index : Int32) : Protocol::RequestShapes::TurnSpec
            role = shape_truthy(entry["role"]?) || entry["type"]?
            case entry["type"]?.try(&.as_s?)
            when "message.input"
              speaker = entry["role"]?.try(&.as_s?).try { |name| ChatCompletions::RequestShapes::SPEAKERS[name]? } ||
                        "user"
              shape_turn(index, role, speaker, shape_content(entry["content"]?))
            when "message.output"
              shape_turn(index, role, "model", shape_content(entry["content"]?))
            when "function.result"
              shape_turn(index, role, "tool", shape_tool_result(entry["result"]?, id: entry["tool_call_id"]?))
            else
              shape_turn(index, role, "model", [shape_conversation_step(entry)])
            end
          end

          private def shape_conversation_step(entry : Hash(String, JSON::Any)) : Protocol::RequestShapes::PartSpec
            return shape_other(entry["type"]?) unless entry["type"]?.try(&.as_s?) == "function.call"

            shape_tool_call(entry["name"]?, entry["arguments"]?, id: entry["tool_call_id"]?)
          end
        end
      end
    end
  end
end
