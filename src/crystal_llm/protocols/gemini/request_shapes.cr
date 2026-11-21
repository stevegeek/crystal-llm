# ported from lib/ruby_llm/protocols/gemini/request_shapes.rb @ ruby_llm 2.2.3
require "json"

module CrystalLLM
  module Protocols
    class Gemini < Protocol
      # Describes generateContent requests, and the countTokens requests that
      # wrap them, as RequestShape objects. CrystalLLM writes media parts in
      # snake case, and a model's own parts replay in camel case. Gemini pairs
      # function responses with calls by position and name, wants data in
      # every part, and from Gemini 3 needs a signature on the first call of
      # each step in the current turn.
      module RequestShapes
        PART_MODIFIERS = %w[thought thoughtSignature thought_signature mediaResolution media_resolution
          videoMetadata video_metadata partMetadata part_metadata]
        DATA_FIELDS = %w[text inlineData inline_data fileData file_data functionCall function_call functionResponse
          function_response executableCode executable_code codeExecutionResult code_execution_result
          toolCall tool_call toolResponse tool_response]
        FUNCTION_DECLARATIONS = %w[functionDeclarations function_declarations]
        THINKING_SETTINGS     = {"includeThoughts", "include_thoughts", "thinkingBudget", "thinking_budget",
                                 "thinkingLevel", "thinking_level"}

        def parse_request_shape(payload : Payload) : RequestShape?
          request = shape_hash(payload["generateContentRequest"]?)
          request = payload if request.empty?
          contents = request["contents"]?.try(&.as_a?)
          return unless contents

          turns = contents.map_with_index { |content, index| shape_gemini_turn(shape_hash(content), index) }
          shape_request(turns, payload: payload, pairing: "position", rules: %w[signed_steps],
            instructions: shape_gemini_parts(
              shape_gemini_truthy(request["systemInstruction"]?) || request["system_instruction"]?),
            tool_names: shape_list(request["tools"]?).flat_map { |tool| shape_gemini_tools(tool) },
            thinking_settings: shape_gemini_thinking(request))
        end

        private def shape_gemini_turn(content : Hash(String, JSON::Any),
                                      index : Int32) : Protocol::RequestShapes::TurnSpec
          parts = shape_gemini_parts(JSON::Any.new(content))
          role = content["role"]?
          shape_turn(index, role, role.try(&.as_s?) == "model" ? "model" : shape_answer(parts), parts)
        end

        private def shape_gemini_parts(content : JSON::Any?) : Array(Protocol::RequestShapes::PartSpec)
          shape_parts(shape_list(shape_hash(content)["parts"]?).map { |part| shape_gemini_part(shape_hash(part)) })
        end

        private def shape_gemini_part(
          part : Hash(String, JSON::Any),
        ) : Protocol::RequestShapes::PartSpec | Array(Protocol::RequestShapes::PartSpec)
          signed = shape_signature?(shape_gemini_truthy(part["thoughtSignature"]?) || part["thought_signature"]?)
          call = shape_gemini_field(part, "functionCall", "function_call")
          response = shape_gemini_field(part, "functionResponse", "function_response")

          if call
            shape_tool_call(call["name"]?, call["args"]?, id: call["id"]?, signed: signed)
          elsif response
            shape_gemini_tool_result(response)
          elsif part.has_key?("text")
            shape_text(part["text"]?, kind: shape_gemini_truthy(part["thought"]?) ? "thinking" : "text",
              signed: signed)
          else
            shape_gemini_data(part, signed)
          end
        end

        # CrystalLLM wraps a result's text in content parts, and Gemini 3 sends
        # a result's media in parts beside it.
        private def shape_gemini_tool_result(
          response : Hash(String, JSON::Any),
        ) : Array(Protocol::RequestShapes::PartSpec)
          result = response["response"]?
          content = shape_hash(result)["content"]?
          content = result unless content.try(&.as_a?)
          shape_tool_result(content, name: response["name"]?) { |part| shape_gemini_part(part) } +
            shape_gemini_parts(JSON::Any.new(response))
        end

        # A thought or a signature alone is a part with no data, which
        # Gemini refuses.
        private def shape_gemini_data(part : Hash(String, JSON::Any),
                                      signed : Bool) : Protocol::RequestShapes::PartSpec
          if data = shape_gemini_field(part, "inlineData", "inline_data")
            return shape_inline(data["data"]?,
              mime_type: shape_gemini_truthy(data["mimeType"]?) || data["mime_type"]?, signed: signed)
          end
          if file = shape_gemini_field(part, "fileData", "file_data")
            return shape_file(mime_type: shape_gemini_truthy(file["mimeType"]?) || file["mime_type"]?)
          end

          spec = if shape_gemini_truthy(part["thought"]?)
                   shape_text(nil, kind: "thinking", signed: signed)
                 else
                   shape_other(part.keys.find { |key| !PART_MODIFIERS.includes?(key) }, signed: signed)
                 end
          spec.without_data = !part.keys.any? { |key| DATA_FIELDS.includes?(key) }
          spec
        end

        private def shape_gemini_field(part : Hash(String, JSON::Any), *keys : String) : Hash(String, JSON::Any)?
          keys.each do |key|
            part[key]?.try(&.as_h?).try { |value| return value }
          end
          nil
        end

        private def shape_gemini_tools(tool : JSON::Any) : Array(JSON::Any?)
          shape_hash(tool).flat_map do |key, value|
            if FUNCTION_DECLARATIONS.includes?(key)
              shape_list(value).map { |declaration| shape_hash(declaration)["name"]? }
            else
              [JSON::Any.new(key).as(JSON::Any?)]
            end
          end
        end

        private def shape_gemini_thinking(request : Hash(String, JSON::Any)) : Hash(String, JSON::Any)
          config = shape_hash(shape_gemini_truthy(request["generationConfig"]?) || request["generation_config"]?)
          shape_settings(shape_gemini_truthy(config["thinkingConfig"]?) || config["thinking_config"]?,
            *THINKING_SETTINGS)
        end

        # Ruby's `value || other` over wire data.
        private def shape_gemini_truthy(value : JSON::Any?) : JSON::Any?
          value if Support::JSONValue.truthy?(value)
        end
      end
    end
  end
end
