# ported from lib/ruby_llm/protocols/converse/streaming.rb @ ruby_llm 2.3.0
require "json"

module CrystalLLM
  module Protocols
    class Converse < Protocol
      # Streaming implementation for Bedrock ConverseStream (AWS Event
      # Stream).
      #
      # Divergence: the block given to `stream_response` is captured, as the
      # base's is. Streamed tool calls are keyed by the content block index,
      # an `Int64`.
      module Streaming
        include Protocols::Bedrock::EventStream

        @thinking_stream : ThinkingStream? = nil
        @stream_text_lengths : Hash(Int64, Int64) = Hash(Int64, Int64).new(0_i64)
        @stream_citations : Hash(Int64, Array(JSON::Any)) = {} of Int64 => Array(JSON::Any)
        @server_tool_blocks : Hash(Int64, ServerToolBlock) = {} of Int64 => ServerToolBlock

        # A server tool call that is still streaming its input.
        private class ServerToolBlock
          getter tool_use : Hash(String, JSON::Any)
          property input : String = ""

          def initialize(@tool_use : Hash(String, JSON::Any))
          end
        end

        def stream_url : String
          "/model/#{escape_model_id(request_model.id)}/converse-stream"
        end

        def stream_response(payload : Hash(String, JSON::Any),
                            additional_headers : Hash(String, String) = {} of String => String,
                            &block : Chunk ->) : Message
          @thinking_stream = ThinkingStream.new
          @stream_text_lengths = Hash(Int64, Int64).new(0_i64)
          @stream_citations = {} of Int64 => Array(JSON::Any)
          @server_tool_blocks = {} of Int64 => ServerToolBlock
          accumulator = Protocol::StreamAccumulator.new(log: ->(message : Proc(String)) { log_stream_debug(&message) })

          @stream_finished = false
          received = false

          url = stream_url
          response = stream_events(url, payload.to_json, additional_headers) do |event|
            received = true
            chunk = build_chunk(event)
            @stream_finished ||= stream_finished?(event, chunk)
            accumulator.add(chunk)
            block.call(chunk)
          end
          require_finished_stream(response, received)

          message = accumulator.to_message(response)
          log_body_debug { "Stream completed: #{message.content}" }
          message
        end

        def build_chunk(data : Hash(String, JSON::Any)) : Chunk
          event = data
          raise_stream_error(event) if stream_error_event?(event)

          metadata_usage, usage = event_usage(event)

          Chunk.new(
            role: "assistant",
            model: Support::JSONValue.string?(event["modelId"]?) || @model.try(&.id),
            content: parse_content_delta(event),
            citations: parse_block_citations(event),
            thinking: Thinking.build(
              text: parse_thinking_delta(event),
              signature: parse_thinking_signature(event)
            ),
            raw_reasoning: streamed_thinking_blocks(event),
            tool_calls: extract_tool_calls(event),
            server_tool_calls: parse_server_tool_call_events(event),
            input_tokens: parse_input_tokens(metadata_usage, usage),
            output_tokens: parse_output_tokens(metadata_usage, usage),
            cache_read_tokens: parse_cache_read_tokens(metadata_usage, usage),
            cache_write_tokens: parse_cache_write_tokens(metadata_usage, usage),
            cache_write_tokens_by_ttl: Chat.cache_write_by_ttl(metadata_usage) || Chat.cache_write_by_ttl(usage),
            thinking_tokens: parse_reasoning_tokens(metadata_usage, usage),
            finish_reason: parse_finish_reason(event)
          )
        end

        private def streamed_thinking_blocks(event : Hash(String, JSON::Any)) : JSON::Any?
          stream = (@thinking_stream ||= ThinkingStream.new)
          stream.add(event)
          stream.raw_reasoning if event.has_key?("messageStop") || event.has_key?("stopReason")
        end

        private def parse_finish_reason(event : Hash(String, JSON::Any)) : String?
          normalize_finish_reason(Support::JSONValue.dig?(event, "messageStop", "stopReason") || event["stopReason"]?)
        end

        private def event_usage(event : Hash(String, JSON::Any)) : {Hash(String, JSON::Any), Hash(String, JSON::Any)}
          {
            Support::JSONValue.dig?(event, "metadata", "usage").try(&.as_h?) || {} of String => JSON::Any,
            event["usage"]?.try(&.as_h?) || {} of String => JSON::Any,
          }
        end

        private def parse_input_tokens(metadata_usage : Hash(String, JSON::Any), usage : Hash(String, JSON::Any)) : Int64?
          bedrock_usage = Support::JSONValue.truthy?(metadata_usage["inputTokens"]?) ? metadata_usage : usage
          Chat.input_tokens(bedrock_usage) if Support::JSONValue.truthy?(bedrock_usage["inputTokens"]?)
        end

        private def parse_output_tokens(metadata_usage : Hash(String, JSON::Any), usage : Hash(String, JSON::Any)) : Int64?
          Support::JSONValue.integer?(metadata_usage["outputTokens"]?) || Support::JSONValue.integer?(usage["outputTokens"]?)
        end

        private def parse_cache_read_tokens(metadata_usage : Hash(String, JSON::Any), usage : Hash(String, JSON::Any)) : Int64?
          Support::JSONValue.integer?(metadata_usage["cacheReadInputTokens"]?) ||
            Support::JSONValue.integer?(usage["cacheReadInputTokens"]?)
        end

        private def parse_cache_write_tokens(metadata_usage : Hash(String, JSON::Any), usage : Hash(String, JSON::Any)) : Int64?
          Support::JSONValue.integer?(metadata_usage["cacheWriteInputTokens"]?) ||
            Support::JSONValue.integer?(usage["cacheWriteInputTokens"]?)
        end

        private def parse_reasoning_tokens(metadata_usage : Hash(String, JSON::Any), usage : Hash(String, JSON::Any)) : Int64?
          Chat.reasoning_tokens(metadata_usage) || Chat.reasoning_tokens(usage)
        end

        private def parse_content_delta(event : Hash(String, JSON::Any)) : String?
          normalized_delta(event)["text"]?.try(&.as_s?)
        end

        # A citation delta arrives before the text it supports, so a block's
        # citations wait for the block to stop and take its span of the
        # response. A block still open when the message stops gives up what
        # it has.
        private def parse_block_citations(event : Hash(String, JSON::Any)) : Array(Citation)
          track_citation_block(event)
          finished_citation_blocks(event).flat_map { |index| take_block_citations(index) }
        end

        private def track_citation_block(event : Hash(String, JSON::Any)) : Nil
          index = event_block_index(event)
          return unless index

          delta = normalized_delta(event)
          if text = delta["text"]?.try(&.as_s?)
            @stream_text_lengths[index] += text.size
          end
          if citation = delta["citation"]?.try { |value| value if value.as_h? }
            (@stream_citations[index] ||= [] of JSON::Any) << citation
          end
        end

        private def finished_citation_blocks(event : Hash(String, JSON::Any)) : Array(Int64)
          return @stream_citations.keys.sort if event.has_key?("messageStop") || event.has_key?("stopReason")
          return [] of Int64 if %w[delta start contentBlockDelta contentBlockStart].any? { |key| event.has_key?(key) }

          [event_block_index(event)].compact
        end

        private def take_block_citations(index : Int64) : Array(Citation)
          length = @stream_text_lengths[index]
          start_index = @stream_text_lengths.sum { |block_index, size| block_index < index ? size : 0_i64 }
          span_start = length.zero? ? nil : start_index
          span_end = length.zero? ? nil : start_index + length

          (@stream_citations.delete(index) || [] of JSON::Any).map do |citation|
            Chat.parse_citation(citation, start_index: span_start, end_index: span_end)
          end
        end

        private def parse_thinking_delta(event : Hash(String, JSON::Any)) : String?
          reasoning_content = normalized_delta(event)["reasoningContent"]?.try(&.as_h?) || {} of String => JSON::Any

          reasoning_text = reasoning_content["reasoningText"]?.try(&.as_h?) || {} of String => JSON::Any
          return Support::JSONValue.string?(reasoning_text["text"]?) if reasoning_text.has_key?("text")
          return Support::JSONValue.string?(reasoning_content["text"]?) if reasoning_content.has_key?("text")
          return "" if [reasoning_text, reasoning_content].any?(&.has_key?("signature"))

          parse_thinking_from_start(event)
        end

        private def parse_thinking_from_start(event : Hash(String, JSON::Any)) : String?
          start = Support::JSONValue.dig?(event, "contentBlockStart", "start", "reasoningContent").try(&.as_h?) ||
                  {} of String => JSON::Any
          return unless start.has_key?("reasoningText")

          Support::JSONValue.string?(Support::JSONValue.dig?(start, "reasoningText", "text")).to_s
        end

        private def parse_thinking_signature(event : Hash(String, JSON::Any)) : String?
          parse_signature_from_delta(event) || parse_signature_from_start(event)
        end

        private def parse_signature_from_delta(event : Hash(String, JSON::Any)) : String?
          reasoning_content = normalized_delta(event)["reasoningContent"]?.try(&.as_h?) || {} of String => JSON::Any
          reasoning_text = reasoning_content["reasoningText"]?.try(&.as_h?) || {} of String => JSON::Any
          Support::JSONValue.string?(reasoning_text["signature"]?) ||
            Support::JSONValue.string?(reasoning_content["signature"]?) ||
            Support::JSONValue.string?(reasoning_content["redactedContent"]?)
        end

        private def parse_signature_from_start(event : Hash(String, JSON::Any)) : String?
          start = Support::JSONValue.dig?(event, "contentBlockStart", "start", "reasoningContent").try(&.as_h?)
          return nil unless start

          reasoning_text = start["reasoningText"]?.try(&.as_h?) || {} of String => JSON::Any
          Support::JSONValue.string?(reasoning_text["signature"]?) || Support::JSONValue.string?(start["redactedContent"]?)
        end

        private def extract_tool_calls(event : Hash(String, JSON::Any)) : Hash(ToolCall::Collection::Key, ToolCall)?
          return parse_tool_call_start(event) if tool_call_start_event?(event)
          return parse_tool_call_delta(event) if tool_call_delta_event?(event)

          nil
        end

        private def tool_call_start_event?(event : Hash(String, JSON::Any)) : Bool
          Support::JSONValue.truthy?(event["contentBlockStart"]?) || Support::JSONValue.truthy?(event["start"]?)
        end

        private def tool_call_delta_event?(event : Hash(String, JSON::Any)) : Bool
          Support::JSONValue.truthy?(event["contentBlockDelta"]?) ||
            Support::JSONValue.truthy?(Support::JSONValue.dig?(event, "delta", "toolUse"))
        end

        private def parse_tool_call_start(event : Hash(String, JSON::Any)) : Hash(ToolCall::Collection::Key, ToolCall)?
          tool_use = (Support::JSONValue.dig?(event, "contentBlockStart", "start", "toolUse") ||
                      Support::JSONValue.dig?(event, "start", "toolUse")).try(&.as_h?)
          return nil unless tool_use

          if Chat.server_tool_use?(tool_use)
            remember_server_tool_block(event, tool_use)
            return nil
          end

          input = tool_use["input"]?
          {
            event_block_index(event).as(ToolCall::Collection::Key) => ToolCall.new(
              provider_call_id: Support::JSONValue.string?(tool_use["toolUseId"]?),
              name: Support::JSONValue.string?(tool_use["name"]?),
              arguments: input && Support::JSONValue.truthy?(input) ? input : {} of String => JSON::Any
            ),
          }
        end

        private def parse_tool_call_delta(event : Hash(String, JSON::Any)) : Hash(ToolCall::Collection::Key, ToolCall)?
          input = Support::JSONValue.dig?(normalized_delta(event), "toolUse", "input")
          return nil unless input && Support::JSONValue.truthy?(input)

          if block = event_block_index(event).try { |index| @server_tool_blocks[index]? }
            block.input += input.as_s? || input.to_json
            return nil
          end

          arguments = input.as_s? || input
          {event_block_index(event).as(ToolCall::Collection::Key) => ToolCall.new(name: nil, arguments: arguments)}
        end

        # Server-executed tool steps stream as typed toolUse and toolResult
        # block starts. Their input deltas are not function-call arguments, so
        # they collect apart and complete the call when its block stops.
        private def parse_server_tool_call_events(event : Hash(String, JSON::Any)) : Array(ServerToolCall)
          start = (Support::JSONValue.dig?(event, "contentBlockStart", "start") || event["start"]?).try(&.as_h?)
          return finished_server_tool_calls(event) unless start

          tool_use = start["toolUse"]?.try(&.as_h?)
          tool_result = start["toolResult"]?.try(&.as_h?)
          if tool_use && Chat.server_tool_use?(tool_use)
            [ServerToolCall.new(type: Support::JSONValue.string?(tool_use["type"]?).to_s,
              name: Support::JSONValue.string?(tool_use["name"]?), id: Support::JSONValue.string?(tool_use["toolUseId"]?),
              input: tool_use["input"]?, raw: start)]
          elsif tool_result && Chat.server_tool_result?(tool_result)
            [ServerToolCall.new(type: Support::JSONValue.string?(tool_result["type"]?).to_s,
              id: Support::JSONValue.string?(tool_result["toolUseId"]?), result: tool_result["content"]?, raw: start)]
          else
            [] of ServerToolCall
          end
        end

        private def remember_server_tool_block(event : Hash(String, JSON::Any),
                                               tool_use : Hash(String, JSON::Any)) : Nil
          index = event_block_index(event)
          return if index.nil?

          @server_tool_blocks[index] = ServerToolBlock.new(tool_use)
        end

        private def finished_server_tool_calls(event : Hash(String, JSON::Any)) : Array(ServerToolCall)
          blocks = finished_citation_blocks(event).compact_map { |index| @server_tool_blocks.delete(index) }
          finished = blocks.reject(&.input.empty?).map do |block|
            arguments = ToolCall.parse_arguments(block.input)[:arguments]
            json_value({"toolUse" => block.tool_use.merge({"input" => JSON::Any.new(arguments)})})
          end
          parse_server_tool_calls(finished)
        end

        private def event_block_index(event : Hash(String, JSON::Any)) : Int64?
          Support::JSONValue.integer?(event["contentBlockIndex"]?) ||
            Support::JSONValue.integer?(Support::JSONValue.dig?(event, "contentBlockStart", "contentBlockIndex")) ||
            Support::JSONValue.integer?(Support::JSONValue.dig?(event, "contentBlockDelta", "contentBlockIndex"))
        end

        private def normalized_delta(event : Hash(String, JSON::Any)) : Hash(String, JSON::Any)
          delta = Support::JSONValue.dig?(event, "contentBlockDelta", "delta") || event["delta"]?
          return {} of String => JSON::Any unless delta

          if fields = delta.as_h?
            return fields
          end

          text = delta.as_s?
          return {} of String => JSON::Any unless text && !text.empty?

          JSON.parse(text).as_h? || {} of String => JSON::Any
        rescue JSON::ParseException
          {} of String => JSON::Any
        end
      end
    end
  end
end
