# ported from lib/ruby_llm/protocols/gemini/streaming.rb @ ruby_llm 2.2.3
require "json"

module CrystalLLM
  module Protocols
    class Gemini < Protocol
      # Streaming methods for the Gemini API implementation.
      module Streaming
        @stream_parts : Array(JSON::Any)? = nil
        @stream_citation_parts : Array(JSON::Any)? = nil
        @stream_metadata_calls : Array(ServerToolCall)? = nil
        @saw_server_part = false

        def stream_url : String
          "models/#{request_model.id}:streamGenerateContent?alt=sse"
        end

        def build_chunk(data : Hash(String, JSON::Any)) : Chunk
          parts = json_list(dig(data, "candidates", 0, "content", "parts"))
          track_stream_parts(data, parts)
          server_tool_calls, raw_content = stream_end_fields(data)

          Chunk.new(
            role: "assistant",
            model: Support::JSONValue.string?(data["modelVersion"]?),
            content: parse_text_content(parts),
            attachments: build_response_content(parts.reject { |part| truthy_value(dig(part, "thought")) }).last,
            citations: parse_stream_citations(data),
            thinking: Thinking.build(
              text: parse_thought_parts(parts),
              signature: parse_thought_signature(parts)
            ),
            input_tokens: input_tokens(data),
            output_tokens: parse_output_tokens(data),
            cache_read_tokens: Support::JSONValue.integer?(dig(data, "usageMetadata", "cachedContentTokenCount")),
            thinking_tokens: Support::JSONValue.integer?(dig(data, "usageMetadata", "thoughtsTokenCount")),
            server_tool_use: parse_server_tool_use(data),
            finish_reason: normalize_finish_reason(parse_finish_reason(data)),
            tool_calls: parse_tool_calls(data),
            continuation: parse_continuation(data),
            server_tool_calls: server_tool_calls,
            raw_content: raw_content
          )
        end

        # Accumulates streamed parts so code-execution turns can be replayed
        # verbatim, mirroring the non-streaming path.
        private def track_stream_parts(data : Hash(String, JSON::Any), parts : Array(JSON::Any)) : Nil
          track_citation_parts(parts)
          (@stream_parts ||= [] of JSON::Any).concat(parts)
          @saw_server_part = true if parts.any? { |part| server_tool_part?(part) }
          metadata_calls = metadata_server_tool_calls(data)
          @stream_metadata_calls = metadata_calls unless metadata_calls.empty?
        end

        private def track_citation_parts(parts : Array(JSON::Any)) : Nil
          citation_parts = (@stream_citation_parts ||= [] of JSON::Any)
          previous = citation_parts.last?
          first = parts.first?

          if previous && first && continued_text?(previous, first)
            text = part_text(previous) + part_text(first)
            citation_parts[-1] = JSON::Any.new(previous.as_h.merge({"text" => JSON::Any.new(text)}))
            parts = parts[1..]
          end
          citation_parts.concat(parts)
        end

        private def continued_text?(previous : JSON::Any, first : JSON::Any) : Bool
          previous_part = previous.as_h?
          first_part = first.as_h?
          return false unless previous_part && first_part

          previous_part.has_key?("text") && first_part.has_key?("text") &&
            (previous_part["thought"]? || JSON::Any.new(false)) == (first_part["thought"]? || JSON::Any.new(false))
        end

        # The server tool calls and the parts to replay that the last event
        # of a stream carries; nil for whichever there is none of.
        private def stream_end_fields(data : Hash(String, JSON::Any)) : {Array(ServerToolCall)?, JSON::Any?}
          return {nil, nil} unless truthy_value(dig(data, "candidates", 0, "finishReason"))

          stream_parts = @stream_parts || [] of JSON::Any
          part_calls = stream_parts.select { |part| server_tool_part?(part) }.map { |part| server_tool_part_call(part) }
          calls = part_calls + (@stream_metadata_calls || [] of ServerToolCall)
          replay = @saw_server_part || parse_continuation(data)
          raw_content = replay ? without_search_suggestions(stream_parts) : nil

          {calls.empty? ? nil : calls, raw_content.nil? || raw_content.empty? ? nil : JSON::Any.new(raw_content)}
        end

        private def parse_stream_citations(data : Hash(String, JSON::Any)) : Array(Citation)
          return [] of Citation unless truthy_value(dig(data, "candidates", 0, "groundingMetadata"))

          parse_citations(data, @stream_citation_parts || [] of JSON::Any)
        end

        private def parse_text_content(parts : Array(JSON::Any)) : String?
          text_parts = parts.reject { |part| truthy_value(dig(part, "thought")) }
          text = text_parts.compact_map { |part| truthy_value(dig(part, "text")).try { |_| part_text(part) } }.join
          text.empty? ? nil : text
        end

        private def parse_output_tokens(data : Hash(String, JSON::Any)) : Int64?
          candidates = Support::JSONValue.integer?(dig(data, "usageMetadata", "candidatesTokenCount")) || 0_i64
          thoughts = Support::JSONValue.integer?(dig(data, "usageMetadata", "thoughtsTokenCount")) || 0_i64
          total = candidates + thoughts
          total.positive? ? total : nil
        end

        private def parse_streaming_error(data : String) : {Int32?, String?}?
          error_data = JSON.parse(data)
          error = error_data.as_h? ? (truthy_value(error_data["error"]?) || error_data) : error_data
          fields = error.as_h?
          return {nil, error.as_s? || error.to_json} unless fields

          {Support::JSONValue.integer?(fields["code"]?).try(&.to_i32), Support::JSONValue.string?(fields["message"]?)}
        rescue error : JSON::ParseException
          log_body_debug { "Failed to parse streaming error: #{error.message}" }
          {500, "Failed to parse error: #{data}"}
        end
      end
    end
  end
end
