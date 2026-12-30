# ported from lib/ruby_llm/protocols/anthropic/streaming.rb @ ruby_llm 2.3.0
require "json"

module CrystalLLM
  module Protocols
    class Anthropic < Protocol
      # Streaming methods of the Anthropic API integration.
      #
      # Divergences from ruby_llm:
      # - The content blocks a stream rebuilds are `Hash(String, JSON::Any)`
      #   values keyed by the block's index, an `Int64?`.
      # - `stream_end_fields` returns the same three fields for every event,
      #   all nil before the stream ends.
      module Streaming
        ERROR_STATUSES = {
          "invalid_request_error" => 400,
          "authentication_error"  => 401,
          "billing_error"         => 402,
          "permission_error"      => 403,
          "not_found_error"       => 404,
          "request_too_large"     => 413,
          "rate_limit_error"      => 429,
          "api_error"             => 500,
          "timeout_error"         => 504,
          "overloaded_error"      => 529,
        }

        # The fields only the last event of a stream carries.
        alias StreamEndFields = NamedTuple(server_tool_calls: Array(ServerToolCall)?, raw_content: JSON::Any?,
          raw_reasoning: JSON::Any?)

        @stream_blocks : Hash(Int64?, Hash(String, JSON::Any))? = nil
        @stream_block_json : Hash(Int64?, String)? = nil
        @saw_server_block : Bool = false
        @stream_container : JSON::Any? = nil

        def stream_response(payload : Hash(String, JSON::Any),
                            additional_headers : Hash(String, String) = {} of String => String,
                            &block : Chunk ->) : Message
          # Ask for an uncompressed stream: a gzip stream flushes
          # infrequently for SSE, batching chunks until each flush.
          message = super(payload, additional_headers.merge({"Accept-Encoding" => "identity"}), &block)
          message.finish_reason == Chat::SCHEMA_ENFORCEMENT_FAILED ? discard_unenforced_calls(message) : message
        end

        private def discard_unenforced_calls(message : Message) : Message
          raw_content = message.raw_content
          if blocks = raw_content.try(&.as_a?)
            raw_content = JSON::Any.new(without_unenforced_calls(blocks, Chat::SCHEMA_ENFORCEMENT_FAILED))
          end
          message.with_tool_calls({} of ToolCall::Collection::Key => ToolCall).with_raw_content(raw_content)
        end

        def stream_url : String
          completion_url
        end

        def stream_finished?(data : Hash(String, JSON::Any), chunk : Chunk) : Bool
          data["type"]?.try(&.as_s?) == "message_stop" || super
        end

        def build_chunk(data : Hash(String, JSON::Any)) : Chunk
          delta_type = Support::JSONValue.string?(Support::JSONValue.dig?(data, "delta", "type"))
          track_stream_blocks(data, delta_type)

          Chunk.new(
            **stream_end_fields(data),
            role: "assistant",
            model: parse_model_id(data),
            content: parse_content_delta(data, delta_type),
            citations: parse_block_citations(data),
            thinking: Thinking.build(
              text: parse_thinking_delta(data, delta_type),
              signature: parse_signature_delta(data, delta_type)
            ),
            input_tokens: parse_input_tokens(data),
            output_tokens: parse_output_tokens(data),
            thinking_tokens: parse_thinking_tokens(data),
            cache_read_tokens: parse_cache_read_tokens(data),
            cache_write_tokens: parse_cache_write_tokens(data),
            cache_write_tokens_by_ttl: parse_cache_write_by_ttl(data),
            server_tool_use: parse_server_tool_use(data),
            tool_calls: extract_tool_calls(data),
            finish_reason: normalize_finish_reason(Support::JSONValue.dig?(data, "delta", "stop_reason"))
          )
        end

        private def parse_server_tool_use(data : Hash(String, JSON::Any)) : Hash(String, JSON::Any)?
          counters = Support::JSONValue.dig?(data, "message", "usage", "server_tool_use") ||
                     Support::JSONValue.dig?(data, "usage", "server_tool_use")
          counters.try(&.as_h?)
        end

        # Reconstructs the response's content blocks from stream events so
        # turns that used server tools can be replayed verbatim, exactly as
        # the non-streaming path does with the response body.
        # Resetting on message_start matters for pause_turn continuations,
        # which stream several messages through one protocol instance.
        private def track_stream_blocks(data : Hash(String, JSON::Any), delta_type : String?) : Nil
          case data["type"]?.try(&.as_s?)
          when "message_start"       then reset_stream_blocks
          when "content_block_start" then track_stream_block_start(data)
          when "content_block_delta" then track_stream_block_delta(data, delta_type)
          when "content_block_stop"  then finalize_stream_block(stream_block_index(data))
          end
          track_stream_container(data)
        end

        private def track_stream_container(data : Hash(String, JSON::Any)) : Nil
          container = truthy_value(Support::JSONValue.dig?(data, "message", "container")) ||
                      truthy_value(Support::JSONValue.dig?(data, "delta", "container"))
          @stream_container = container if container
        end

        private def reset_stream_blocks : Nil
          @stream_blocks = {} of Int64? => Hash(String, JSON::Any)
          @stream_block_json = {} of Int64? => String
          @saw_server_block = false
          @stream_container = nil
        end

        private def track_stream_block_start(data : Hash(String, JSON::Any)) : Nil
          block = Support::Utils.deep_dup(data["content_block"]?.try(&.as_h?) || {} of String => JSON::Any)
          index = stream_block_index(data)
          (@stream_blocks ||= {} of Int64? => Hash(String, JSON::Any))[index] = block
          @saw_server_block = true if native_block?(JSON::Any.new(block))
          return unless Support::JSONValue.string?(block["type"]?).to_s.ends_with?("tool_use")

          (@stream_block_json ||= {} of Int64? => String)[index] = ""
        end

        private def track_stream_block_delta(data : Hash(String, JSON::Any), delta_type : String?) : Nil
          index = stream_block_index(data)
          block = @stream_blocks.try(&.[index]?)
          return unless block

          delta = data["delta"]?.try(&.as_h?) || {} of String => JSON::Any
          case delta_type
          when "text_delta"      then append_stream_text(block, "text", delta["text"]?)
          when "thinking_delta"  then append_stream_text(block, "thinking", delta["thinking"]?)
          when "signature_delta" then block["signature"] = delta["signature"]? || JSON::Any.new(nil)
          when "input_json_delta"
            json = @stream_block_json
            if json && json.has_key?(index)
              json[index] += Support::JSONValue.string?(delta["partial_json"]?).to_s
            end
          when "citations_delta"
            citations = block["citations"]?.try(&.as_a?) || [] of JSON::Any
            block["citations"] = JSON::Any.new(citations + [delta["citation"]? || JSON::Any.new(nil)])
          when "compaction_delta" then append_stream_text(block, "content", delta["content"]?)
          end
        end

        private def append_stream_text(block : Hash(String, JSON::Any), key : String, text : JSON::Any?) : Nil
          block[key] = JSON::Any.new(
            Support::JSONValue.string?(block[key]?).to_s + Support::JSONValue.string?(text).to_s)
        end

        private def finalize_stream_block(index : Int64?) : Nil
          json = @stream_block_json.try(&.[index]?)
          block = @stream_blocks.try(&.[index]?)
          return unless json && block

          block["input"] = json.empty? ? stream_block_input(block) : parse_stream_block_input(json, block)
        end

        private def parse_stream_block_input(json : String, block : Hash(String, JSON::Any)) : JSON::Any
          JSON.parse(json)
        rescue JSON::ParseException
          stream_block_input(block)
        end

        # The input a block opened with, or an empty object.
        private def stream_block_input(block : Hash(String, JSON::Any)) : JSON::Any
          input = block["input"]?
          Support::JSONValue.truthy?(input) && input ? input : JSON::Any.new({} of String => JSON::Any)
        end

        private def stream_end_fields(data : Hash(String, JSON::Any)) : StreamEndFields
          unless data["type"]?.try(&.as_s?) == "message_stop"
            return {server_tool_calls: nil, raw_content: nil, raw_reasoning: nil}
          end

          blocks = stream_block_list
          {
            server_tool_calls: parse_server_tool_calls(blocks),
            raw_content:       keep_stream_blocks?(blocks) ? JSON::Any.new(with_container(blocks, @stream_container)) : nil,
            raw_reasoning:     parse_thinking_blocks(blocks),
          }
        end

        private def keep_stream_blocks?(blocks : Array(JSON::Any)) : Bool
          @saw_server_block || @continuing_turn || interleaved_thinking?(blocks)
        end

        private def stream_block_list : Array(JSON::Any)
          blocks = @stream_blocks
          return [] of JSON::Any unless blocks

          blocks.to_a.sort_by! { |(index, _)| index || -1_i64 }.map { |(_, block)| JSON::Any.new(block) }
        end

        private def parse_content_delta(data : Hash(String, JSON::Any), delta_type : String?) : String?
          return Support::JSONValue.string?(Support::JSONValue.dig?(data, "delta", "text")) if delta_type == "text_delta"

          nil
        end

        # A citation delta arrives before the text it supports, so a block's
        # citations wait for the block to stop and take its span of the response.
        private def parse_block_citations(data : Hash(String, JSON::Any)) : Array(Citation)?
          return nil unless data["type"]?.try(&.as_s?) == "content_block_stop"

          index = stream_block_index(data)
          block = @stream_blocks.try(&.[index]?)
          citations = (block.try(&.["citations"]?).try(&.as_a?) || [] of JSON::Any).select do |citation|
            Support::JSONValue.truthy?(citation)
          end
          return nil if block.nil? || citations.empty?

          text = Support::JSONValue.string?(block["text"]?).to_s
          start_index = stream_text_length_before(index)
          citations.map do |citation|
            Chat.parse_citation(citation, text: text, start_index: start_index, end_index: start_index + text.size)
          end
        end

        private def stream_text_length_before(index : Int64?) : Int64
          blocks = @stream_blocks
          return 0_i64 unless blocks && index

          blocks.sum do |block_index, block|
            if block_index && block_index < index && block["type"]?.try(&.as_s?) == "text"
              Support::JSONValue.string?(block["text"]?).to_s.size.to_i64
            else
              0_i64
            end
          end
        end

        private def parse_thinking_delta(data : Hash(String, JSON::Any), delta_type : String?) : String?
          if delta_type == "thinking_delta"
            return Support::JSONValue.string?(Support::JSONValue.dig?(data, "delta", "thinking"))
          end
          return "" if delta_type == "signature_delta"

          nil
        end

        private def parse_signature_delta(data : Hash(String, JSON::Any), delta_type : String?) : String?
          if delta_type == "signature_delta"
            return Support::JSONValue.string?(Support::JSONValue.dig?(data, "delta", "signature"))
          end
          return parse_thinking_signature(stream_block_list) if data["type"]?.try(&.as_s?) == "message_stop"

          nil
        end

        private def json_delta?(data : Hash(String, JSON::Any)) : Bool
          data["type"]?.try(&.as_s?) == "content_block_delta" &&
            Support::JSONValue.string?(Support::JSONValue.dig?(data, "delta", "type")) == "input_json_delta"
        end

        private def parse_streaming_error(data : String) : {Int32?, String?}?
          error_data = JSON.parse(data).as_h?
          return unless error_data && error_data["type"]?.try(&.as_s?) == "error"

          error = error_data["error"]?
          details = error.try(&.as_h?)
          return {500, stream_error_text(error)} unless details

          type = details["type"]?.try(&.as_s?)
          {type ? ERROR_STATUSES.fetch(type, 500) : 500, Support::JSONValue.string?(details["message"]?)}
        end

        # Ruby's `to_s` of a parsed JSON value.
        private def stream_error_text(value : JSON::Any?) : String
          return "" if value.nil? || value.raw.nil?

          value.as_s? || value.to_json
        end

        private def stream_block_index(data : Hash(String, JSON::Any)) : Int64?
          Support::JSONValue.integer?(data["index"]?)
        end
      end
    end
  end
end
