# ported from lib/ruby_llm/protocols/responses/request_shapes.rb @ ruby_llm 2.2.3
require "json"

module CrystalLLM
  module Protocols
    class Responses < ChatCompletions
      # Describes Responses API requests, including token counting and
      # compaction, as RequestShape objects. Each input item is a turn, and a
      # call's output answers the call by id.
      module RequestShapes
        def parse_request_shape(payload : Payload) : RequestShape?
          input = payload["input"]?.try(&.as_a?)
          return unless input

          turns = input.map_with_index do |entry, index|
            item = shape_hash(entry)
            shape_turn(index, item["role"]? || item["type"]?, shape_input_speaker(item), shape_input_item(item))
          end
          shape_request(turns, payload: payload, instructions: shape_instructions(payload["instructions"]?),
            tool_names: shape_list(payload["tools"]?).map { |tool| shape_tool_name(tool) },
            thinking_settings: shape_settings(payload["reasoning"]?, "effort", "summary"))
        end

        private def shape_input_speaker(item : Hash(String, JSON::Any)) : String
          case type = item["type"]?.try(&.as_s?)
          when nil, "message"
            ChatCompletions::RequestShapes::SPEAKERS.fetch(item["role"]?.try(&.as_s?) || "", "user")
          when /_output\z|_response\z/ then "tool"
          else                              "model"
          end
        end

        private def shape_input_item(item : Hash(String, JSON::Any)) : Array(Protocol::RequestShapes::PartSpec)
          case item["type"]?.try(&.as_s?)
          when nil, "message" then shape_input_content(item["content"]?)
          when "function_call"
            [shape_tool_call(item["name"]?, item["arguments"]?, id: item["call_id"]?)]
          when "function_call_output"
            shape_tool_result(item["output"]?, id: item["call_id"]?) { |part| shape_input_part(part) }
          when "reasoning"
            [shape_summary(item["summary"]?, signed: shape_signature?(item["encrypted_content"]?))]
          else [shape_other(item["type"]?)]
          end
        end

        private def shape_input_content(content : JSON::Any?) : Array(Protocol::RequestShapes::PartSpec)
          return [shape_text(content)] if content.try(&.as_s?)

          shape_list(content).map { |part| shape_input_part(shape_hash(part)) }
        end

        private def shape_input_part(part : Hash(String, JSON::Any)) : Protocol::RequestShapes::PartSpec
          case part["type"]?.try(&.as_s?)
          when "input_text", "output_text" then shape_text(part["text"]?)
          when "input_image"
            part.has_key?("file_id") ? shape_file(kind: "image") : shape_url(part["image_url"]?, kind: "image")
          when "input_file"  then shape_input_file(part)
          when "input_audio" then shape_inline(shape_hash(part["input_audio"]?)["data"]?, kind: "audio")
          else                    shape_other(part["type"]?)
          end
        end

        private def shape_input_file(part : Hash(String, JSON::Any)) : Protocol::RequestShapes::PartSpec
          return shape_file(kind: "document") if part.has_key?("file_id")
          return shape_url(part["file_url"]?, kind: "document") if part.has_key?("file_url")

          shape_url(part["file_data"]?, kind: "document")
        end
      end
    end
  end
end
