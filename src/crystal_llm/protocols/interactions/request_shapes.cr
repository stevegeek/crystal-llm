# ported from lib/ruby_llm/protocols/interactions/request_shapes.rb @ ruby_llm 2.2.3
require "json"

module CrystalLLM
  module Protocols
    class Interactions < Protocol
      # Describes Interactions requests as RequestShape objects. Each input
      # step is a turn. A function result answers its call by id, and like
      # Gemini, the first call of each step in the current turn needs a
      # signature.
      module RequestShapes
        SPEAKERS    = {"user_input" => "user", "function_result" => "tool"}
        MEDIA_KINDS = {"image" => "image", "audio" => "audio", "video" => "video", "document" => "document"}

        def parse_request_shape(payload : Payload) : RequestShape?
          input = payload["input"]?.try(&.as_a?)
          return unless input

          turns = input.map_with_index do |entry, index|
            item = shape_hash(entry)
            type = item["type"]?.try(&.as_s?)
            shape_turn(index, item["type"]?, SPEAKERS.fetch(type.to_s, "model"), shape_interaction_entry(item))
          end
          shape_request(turns, payload: payload, rules: ["signed_steps"],
            instructions: shape_instructions(payload["system_instruction"]?),
            tool_names: shape_list(payload["tools"]?).map { |tool| shape_tool_name(tool) },
            thinking_settings: shape_settings(payload["generation_config"]?, "thinking_level", "thinking_summaries"))
        end

        private def shape_interaction_entry(entry : Hash(String, JSON::Any)) : Array(Protocol::RequestShapes::PartSpec)
          signed = shape_signature?(entry["signature"]?)
          case entry["type"]?.try(&.as_s?)
          when "user_input", "model_output" then shape_interaction_content(entry["content"]?)
          when "function_call"
            [shape_tool_call(entry["name"]?, entry["arguments"]?, id: entry["id"]?, signed: signed)]
          when "function_result"
            shape_tool_result(entry["result"]?, name: entry["name"]?, id: entry["call_id"]?) do |part|
              shape_interaction_part(part)
            end
          when "thought" then [shape_summary(entry["summary"]?, signed: signed)]
          else                [shape_other(entry["type"]?, signed: signed)]
          end
        end

        private def shape_interaction_content(content : JSON::Any?) : Array(Protocol::RequestShapes::PartSpec)
          return [shape_text(content)] if content.try(&.as_s?)

          shape_list(content).map { |part| shape_interaction_part(shape_hash(part)) }
        end

        private def shape_interaction_part(part : Hash(String, JSON::Any)) : Protocol::RequestShapes::PartSpec
          type = part["type"]?.try(&.as_s?)
          kind = MEDIA_KINDS[type.to_s]?
          return shape_text(part["text"]?) if type == "text"
          return shape_other(part["type"]?) unless kind
          return shape_inline(part["data"]?, kind: kind, mime_type: part["mime_type"]?) if part.has_key?("data")

          shape_url(part["uri"]?, kind: kind, mime_type: part["mime_type"]?)
        end
      end
    end
  end
end
