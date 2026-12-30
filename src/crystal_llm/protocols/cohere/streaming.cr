# ported from lib/ruby_llm/protocols/cohere/streaming.rb @ ruby_llm 2.3.0
require "json"

module CrystalLLM
  module Protocols
    class Cohere < Protocol
      # Streaming methods of the Cohere v2 API integration.
      #
      # Divergence from ruby_llm: a content block without an index counts as
      # block 0.
      module Streaming
        @stream_thinking : Bool = false
        @stream_content_lengths : Hash(Int64, Int32)? = nil

        def stream_url : String
          completion_url
        end

        def stream_response(payload : Hash(String, JSON::Any),
                            additional_headers : Hash(String, String) = {} of String => String,
                            &block : Chunk ->) : Message
          @stream_thinking = false
          super(payload, additional_headers, &block)
        end

        def build_chunk(data : Hash(String, JSON::Any)) : Chunk
          type = data["type"]?.try(&.as_s?)
          raise_failed_stream(data) if stream_string(data, "delta", "finish_reason") == "ERROR"
          track_content_lengths(data, type)

          Chunk.new(
            **stream_usage(Support::JSONValue.dig?(data, "delta", "usage")),
            role: "assistant",
            model: @model.try(&.id),
            content: parse_content_delta(data, type),
            citations: parse_citations_delta(data, type),
            thinking: Thinking.build(text: parse_thinking_delta(data, type)),
            tool_calls: extract_tool_calls(data, type),
            finish_reason: normalize_finish_reason(Support::JSONValue.dig?(data, "delta", "finish_reason"))
          )
        end

        private def stream_string(data : Hash(String, JSON::Any), *path : String) : String?
          Support::JSONValue.dig?(data, *path).try(&.as_s?)
        end

        private def stream_index(data : Hash(String, JSON::Any)) : Int64
          Support::JSONValue.integer?(data["index"]?) || 0_i64
        end

        private def raise_failed_stream(data : Hash(String, JSON::Any)) : NoReturn
          raise_failed_generation(stream_string(data, "delta", "error"),
            response: build_stream_error_response(JSON::Any.new(data), nil, 500))
        end

        # Citation spans are offsets into their own content block, so the
        # running length of every earlier text block is what turns them into
        # offsets into the accumulated response content.
        private def track_content_lengths(data : Hash(String, JSON::Any), type : String?) : Nil
          return unless type == "content-delta"

          text = stream_string(data, "delta", "message", "content", "text")
          return unless text

          lengths = (@stream_content_lengths ||= Hash(Int64, Int32).new(0))
          lengths[stream_index(data)] += text.size
        end

        private def content_offset(index : Int64) : Int32
          lengths = @stream_content_lengths
          return 0 unless lengths

          lengths.sum { |block_index, length| block_index < index ? length : 0 }
        end

        private def parse_content_delta(data : Hash(String, JSON::Any), type : String?) : String?
          stream_string(data, "delta", "message", "content", "text") if type == "content-delta"
        end

        private def parse_thinking_block_delta(data : Hash(String, JSON::Any)) : String?
          thinking = stream_string(data, "delta", "message", "content", "thinking")
          @stream_thinking = true if thinking
          thinking
        end

        private def parse_thinking_delta(data : Hash(String, JSON::Any), type : String?) : String?
          case type
          when "content-delta"   then parse_thinking_block_delta(data)
          when "tool-plan-delta" then @stream_thinking ? nil : stream_string(data, "delta", "message", "tool_plan")
          end
        end

        private def parse_citations_delta(data : Hash(String, JSON::Any), type : String?) : Array(Citation)?
          return nil unless type == "citation-start"

          citation = Support::JSONValue.dig?(data, "delta", "message", "citations")
          return nil unless citation && citation.as_h?

          index = Support::JSONValue.integer?(citation["content_index"]?) || 0_i64
          [parse_citation(citation, {index => content_offset(index)})]
        end

        private def extract_tool_calls(data : Hash(String, JSON::Any),
                                       type : String?) : Hash(ToolCall::Collection::Key, ToolCall)?
          case type
          when "tool-call-start" then stream_tool_call_start(data)
          when "tool-call-delta" then stream_tool_call_delta(data)
          end
        end

        private def stream_tool_call_start(data : Hash(String, JSON::Any)) : Hash(ToolCall::Collection::Key, ToolCall)?
          tool_call = Support::JSONValue.dig?(data, "delta", "message", "tool_calls")
          return nil unless tool_call && tool_call.as_h?

          call = ToolCall.new(
            provider_call_id: Support::JSONValue.string?(tool_call["id"]?),
            name: Support::JSONValue.string?(Support::JSONValue.dig?(tool_call, "function", "name")),
            arguments: Support::JSONValue.string?(Support::JSONValue.dig?(tool_call, "function", "arguments")).to_s
          )
          {stream_tool_call_key(data) => call}
        end

        private def stream_tool_call_delta(data : Hash(String, JSON::Any)) : Hash(ToolCall::Collection::Key, ToolCall)?
          arguments = stream_string(data, "delta", "message", "tool_calls", "function", "arguments")
          return nil unless arguments

          {stream_tool_call_key(data) => ToolCall.new(name: nil, arguments: arguments)}
        end

        private def stream_tool_call_key(data : Hash(String, JSON::Any)) : ToolCall::Collection::Key
          case raw = data["index"]?.try(&.raw)
          when String, Int64 then raw
          when Nil           then nil
          else                    raw.to_s
          end
        end

        private def stream_usage(usage : JSON::Any?) : Chat::Usage
          return {input_tokens: nil, output_tokens: nil, thinking_tokens: nil} unless usage && usage.raw

          usage_tokens(usage)
        end
      end
    end
  end
end
