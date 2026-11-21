# ported from lib/ruby_llm/protocols/anthropic/request_shapes.rb @ ruby_llm 2.2.3
require "json"

module CrystalLLM
  module Protocols
    class Anthropic < Protocol
      # Describes Messages API requests, and the token counting requests
      # that share their shape, as RequestShape objects. Claude pairs tool
      # results with calls by id and takes a thinking block back only with
      # its signature.
      module RequestShapes
        MEDIA_KINDS       = {"image" => "image", "document" => "document"}
        THINKING_SETTINGS = %w[type budget_tokens display]

        def parse_request_shape(payload : Payload) : RequestShape?
          messages = payload["messages"]?.try(&.as_a?)
          return unless messages

          turns = messages.map_with_index { |message, index| shape_anthropic_turn(shape_hash(message), index) }
          shape_request(turns, payload: payload, rules: %w[signed_thinking],
            instructions: shape_anthropic_content(payload["system"]?),
            tool_names: shape_list(payload["tools"]?).map { |tool| shape_tool_name(tool) },
            thinking_settings: shape_anthropic_thinking(payload))
        end

        private def shape_anthropic_thinking(payload : Payload) : Hash(String, JSON::Any)
          effort = shape_settings(payload["output_config"]?, "effort")
          shape_settings(payload["thinking"]?, "type", "budget_tokens", "display").merge(effort)
        end

        private def shape_anthropic_turn(message : Hash(String, JSON::Any),
                                         index : Int32) : Protocol::RequestShapes::TurnSpec
          parts = shape_anthropic_content(message["content"]?)
          role = message["role"]?
          shape_turn(index, role, role.try(&.as_s?) == "assistant" ? "model" : shape_answer(parts), parts)
        end

        private def shape_anthropic_content(content : JSON::Any?) : Array(Protocol::RequestShapes::PartSpec)
          return [shape_text(content)] if content.try(&.as_s?)

          shape_list(content).flat_map { |block| shape_anthropic_block(shape_hash(block)) }
        end

        private def shape_anthropic_block(block : Hash(String, JSON::Any)) : Array(Protocol::RequestShapes::PartSpec)
          type = block["type"]?.try(&.as_s?)
          case type
          when "text" then [shape_text(block["text"]?)]
          when "thinking" then [shape_text(block["thinking"]?, kind: "thinking",
            signed: shape_signature?(block["signature"]?))]
          when "redacted_thinking" then [shape_text(nil, kind: "thinking", signed: shape_signature?(block["data"]?))]
          when "tool_use"          then [shape_tool_call(block["name"]?, block["input"]?, id: block["id"]?)]
          when "tool_result"
            shape_tool_result(block["content"]?, id: block["tool_use_id"]?) { |inner| shape_anthropic_block(inner) }
          when "image", "document"
            [shape_anthropic_source(MEDIA_KINDS[type], shape_hash(block["source"]?))]
          else [shape_other(block["type"]?)]
          end
        end

        private def shape_anthropic_source(kind : String,
                                           source : Hash(String, JSON::Any)) : Protocol::RequestShapes::PartSpec
          case source["type"]?.try(&.as_s?)
          when "base64" then shape_inline(source["data"]?, kind: kind, mime_type: source["media_type"]?)
          when "text" then shape_media(kind, source: "inline", size: shape_length(source["data"]?),
            mime_type: source["media_type"]?)
          when "url"  then shape_media(kind, source: "url")
          when "file" then shape_file(kind: kind)
          else             shape_media(kind, source: "inline", size: shape_length(source["content"]?))
          end
        end
      end
    end
  end
end
