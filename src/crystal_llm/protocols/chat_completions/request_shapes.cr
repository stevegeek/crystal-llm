# ported from lib/ruby_llm/protocols/chat_completions/request_shapes.rb @ ruby_llm 2.2.3
require "json"

module CrystalLLM
  module Protocols
    class ChatCompletions < Protocol
      # Describes Chat Completions requests as RequestShape objects. Cohere
      # v2 sends messages in the same shape. Tool messages answer calls by id.
      module RequestShapes
        SPEAKERS = {
          "system" => "system", "developer" => "system", "assistant" => "model", "tool" => "tool",
          "function" => "tool",
        }

        def parse_request_shape(payload : Payload) : RequestShape?
          messages = payload["messages"]?.try(&.as_a?)
          return unless messages

          turns = messages.map_with_index { |message, index| shape_message(shape_hash(message), index) }
          tool_names = shape_list(payload["tools"]?).map { |tool| shape_function_name(tool) }
          shape_request(turns, payload: payload, tool_names: tool_names,
            thinking_settings: shape_reasoning_settings(payload))
        end

        private def shape_message(message : Hash(String, JSON::Any),
                                  index : Int32) : Protocol::RequestShapes::TurnSpec
          speaker = message["role"]?.try(&.as_s?).try { |role| SPEAKERS[role]? } || "user"
          content = message["content"]?
          parts = shape_message_thinking(message)
          if speaker == "tool"
            parts.concat(shape_tool_result(content, name: message["name"]?, id: message["tool_call_id"]?) do |block|
              shape_content_part(block)
            end)
          else
            parts.concat(shape_content(content))
          end
          parts.concat(shape_list(message["tool_calls"]?).map { |call| shape_function_call(shape_hash(call)) })
          shape_turn(index, message["role"]?, speaker, parts)
        end

        private def shape_reasoning_settings(payload : Payload) : Hash(String, JSON::Any)
          shape_settings(JSON::Any.new(payload), "reasoning_effort")
            .merge(shape_settings(payload["reasoning"]?, "effort", "max_tokens", "enabled", "exclude"))
            .merge(shape_settings(payload["thinking"]?, "type", "token_budget", "budget_tokens"))
        end

        private def shape_message_thinking(message : Hash(String, JSON::Any)) : Array(Protocol::RequestShapes::PartSpec)
          if details = message["reasoning_details"]?.try(&.as_a?)
            return details.map { |detail| shape_reasoning_detail(shape_hash(detail)) }
          end

          text = shape_truthy(message["reasoning_content"]?) || shape_truthy(message["reasoning"]?)
          signed = shape_signature?(message["reasoning_signature"]?)
          return [] of Protocol::RequestShapes::PartSpec unless text || signed

          [shape_text(text, kind: "thinking", signed: signed)]
        end

        private def shape_reasoning_detail(detail : Hash(String, JSON::Any)) : Protocol::RequestShapes::PartSpec
          case detail["type"]?.try(&.as_s?)
          when "reasoning.encrypted"
            shape_text(nil, kind: "thinking", signed: shape_signature?(detail["data"]?))
          when "reasoning.summary"
            shape_text(detail["summary"]?, kind: "thinking")
          else
            shape_text(detail["text"]?, kind: "thinking", signed: shape_signature?(detail["signature"]?))
          end
        end

        private def shape_content(content : JSON::Any?) : Array(Protocol::RequestShapes::PartSpec)
          return [shape_text(content)] if content.try(&.as_s?)

          shape_list(content).map { |part| shape_content_part(shape_hash(part)) }
        end

        private def shape_content_part(part : Hash(String, JSON::Any)) : Protocol::RequestShapes::PartSpec
          case part["type"]?.try(&.as_s?)
          when "text"         then shape_text(part["text"]?)
          when "image_url"    then shape_url(shape_url_field(part["image_url"]?), kind: "image")
          when "video_url"    then shape_url(shape_url_field(part["video_url"]?), kind: "video")
          when "input_audio"  then shape_inline(shape_hash(part["input_audio"]?)["data"]?, kind: "audio")
          when "file"         then shape_content_file(shape_hash(part["file"]?))
          when "document_url" then shape_url(shape_url_field(part["document_url"]?), kind: "document")
          when "file_url"     then shape_file_url(shape_url_field(part["file_url"]?))
          when "thinking"     then shape_content_thinking(part)
          else                     shape_other(part["type"]?)
          end
        end

        private def shape_url_field(value : JSON::Any?) : JSON::Any?
          fields = value.try(&.as_h?)
          fields ? fields["url"]? : value
        end

        private def shape_content_file(file : Hash(String, JSON::Any)) : Protocol::RequestShapes::PartSpec
          return shape_file(kind: "document") if file.has_key?("file_id")

          shape_url(file["file_data"]?, kind: "document")
        end

        # Perplexity sends a document's bytes as bare base64 where its link
        # would go, and base64 never holds the colon that starts a scheme.
        private def shape_file_url(url : JSON::Any?) : Protocol::RequestShapes::PartSpec
          text = url.try(&.as_s?)
          return shape_inline(url, kind: "document") if text && !text.includes?(':')

          shape_url(url, kind: "document")
        end

        private def shape_content_thinking(part : Hash(String, JSON::Any)) : Protocol::RequestShapes::PartSpec
          thinking = part["thinking"]?
          signed = shape_signature?(part["signature"]?)
          return shape_summary(thinking, signed: signed) if thinking.try(&.as_a?)

          shape_text(thinking, kind: "thinking", signed: signed)
        end

        private def shape_function_call(call : Hash(String, JSON::Any)) : Protocol::RequestShapes::PartSpec
          function = shape_hash(call["function"]?)
          signature = shape_hash(shape_hash(call["extra_content"]?)["google"]?)["thought_signature"]?
          shape_tool_call(function["name"]?, function["arguments"]?, id: call["id"]?,
            signed: shape_signature?(signature))
        end

        private def shape_function_name(tool : JSON::Any) : JSON::Any?
          fields = shape_hash(tool)
          shape_truthy(shape_hash(fields["function"]?)["name"]?) || fields["type"]?
        end

        # Ruby's `value || other` over wire data.
        private def shape_truthy(value : JSON::Any?) : JSON::Any?
          value if Support::JSONValue.truthy?(value)
        end
      end
    end
  end
end
