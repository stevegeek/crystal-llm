# ported from lib/ruby_llm/protocols/converse/request_shapes.rb @ ruby_llm 2.3.0
require "json"

module CrystalLLM
  module Protocols
    class Converse < Protocol
      # Describes Converse requests, and the token counting requests that
      # wrap them, as RequestShape objects. A content block is a union keyed
      # by its kind, and media names a format instead of a MIME type.
      # Converse wants user and assistant messages to alternate, pairs tool
      # results with uses by id, and takes reasoning back only with its
      # signature.
      module RequestShapes
        MEDIA_KINDS = {"image" => "image", "audio" => "audio", "video" => "video", "document" => "document"}

        def parse_request_shape(payload : Payload) : RequestShape?
          request = shape_hash(shape_hash(payload["input"]?)["converse"]?)
          request = payload if request.empty?
          messages = request["messages"]?.try(&.as_a?)
          return unless messages

          turns = messages.map_with_index { |message, index| shape_converse_turn(shape_hash(message), index) }
          tools = shape_list(shape_hash(request["toolConfig"]?)["tools"]?)
          shape_request(turns, payload: payload, rules: %w[alternating_roles signed_thinking],
            instructions: shape_converse_blocks(request["system"]?),
            tool_names: tools.map { |tool| shape_converse_tool_name(shape_hash(tool)) },
            thinking_settings: shape_converse_thinking(request))
        end

        private def shape_converse_turn(message : Hash(String, JSON::Any), index : Int32) : Protocol::RequestShapes::TurnSpec
          parts = shape_converse_blocks(message["content"]?)
          role = message["role"]?
          shape_turn(index, role, role.try(&.as_s?) == "assistant" ? "model" : shape_answer(parts), parts)
        end

        private def shape_converse_blocks(blocks : JSON::Any?) : Array(Protocol::RequestShapes::PartSpec)
          shape_list(blocks).flat_map { |block| shape_converse_block(shape_hash(block)) }
        end

        private def shape_converse_block(block : Hash(String, JSON::Any)) : Array(Protocol::RequestShapes::PartSpec)
          type, value = block.first? || {nil, nil}
          return [shape_text(value)] if type == "text" || type == "json"

          fields = shape_hash(value)
          case type
          when "toolUse" then [shape_tool_call(fields["name"]?, fields["input"]?, id: fields["toolUseId"]?)]
          when "toolResult"
            shape_tool_result(fields["content"]?, id: fields["toolUseId"]?) { |inner| shape_converse_block(inner) }
          when "reasoningContent" then [shape_converse_reasoning(fields)]
          when "image", "audio", "video", "document"
            [shape_converse_media(MEDIA_KINDS[type], fields)]
          else [shape_other(type)]
          end
        end

        private def shape_converse_reasoning(reasoning : Hash(String, JSON::Any)) : Protocol::RequestShapes::PartSpec
          unless reasoning.has_key?("reasoningText")
            return shape_text(nil, kind: "thinking", signed: shape_signature?(reasoning["redactedContent"]?))
          end

          text = shape_hash(reasoning["reasoningText"]?)
          shape_text(text["text"]?, kind: "thinking", signed: shape_signature?(text["signature"]?))
        end

        private def shape_converse_media(kind : String, media : Hash(String, JSON::Any)) : Protocol::RequestShapes::PartSpec
          source = shape_hash(media["source"]?)
          mime_type = shape_converse_mime_type(kind, media["format"]?)
          return shape_inline(source["bytes"]?, kind: kind, mime_type: mime_type) if source.has_key?("bytes")
          return shape_file(kind: kind, mime_type: mime_type) unless source.has_key?("text")

          shape_media(kind, source: "inline", size: shape_length(source["text"]?), mime_type: mime_type)
        end

        # A format can name a container that holds either sound or video,
        # such as mp4, so its MIME type counts only when it agrees.
        private def shape_converse_mime_type(kind : String, format : JSON::Any?) : String?
          name = format.try(&.as_s?)
          return unless name

          mime_type = CrystalLLM::Files::MimeType.for(name: "file.#{name}")
          mime_type if mime_type != "application/octet-stream" && shape_media_kind(mime_type) == kind
        end

        private def shape_converse_tool_name(tool : Hash(String, JSON::Any)) : JSON::Any?
          shape_hash(tool["toolSpec"]?)["name"]? || shape_hash(tool["systemTool"]?)["name"]?
        end

        # Each model family takes its reasoning settings in a field of its
        # own, and some name an effort with a bare reasoning_config.
        private def shape_converse_thinking(request : Hash(String, JSON::Any)) : Hash(String, JSON::Any)
          fields = shape_hash(request["additionalModelRequestFields"]?)
          fields_value = JSON::Any.new(fields)
          shape_settings(fields_value, "reasoning_config", "reasoning_effort")
            .merge(shape_settings(fields["reasoning_config"]?, "type", "budget_tokens"))
            .merge(shape_settings(fields["reasoningConfig"]?, "type", "maxReasoningEffort"))
            .merge(shape_settings(fields["thinking"]?, "type"))
            .merge(shape_settings(fields["output_config"]?, "effort"))
        end
      end
    end
  end
end
