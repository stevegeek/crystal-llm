# ported from lib/ruby_llm/protocols/chat_completions/streaming.rb @ ruby_llm 2.3.0
require "json"

module CrystalLLM
  module Protocols
    class ChatCompletions < Protocol
      # Streaming methods of the OpenAI API integration.
      module Streaming
        ERROR_STATUSES = {
          "authentication_error" => 401,
          "invalid_api_key"      => 401,
          "rate_limit_exceeded"  => 429,
          "insufficient_quota"   => 429,
          "server_error"         => 500,
          "service_unavailable"  => 503,
          "overloaded_error"     => 529,
        }

        @think_tags : ThinkTags? = nil

        def stream_url : String
          completion_url
        end

        def stream_response(payload : Hash(String, JSON::Any),
                            additional_headers : Hash(String, String) = {} of String => String,
                            &block : Chunk ->) : Message
          @think_tags = split_think_tags? ? ThinkTags.new : nil
          super(payload, additional_headers, &block)
        end

        def build_chunk(data : Hash(String, JSON::Any)) : Chunk
          usage = data["usage"]?.try(&.as_h?) || {} of String => JSON::Any
          delta = Support::JSONValue.dig?(data, "choices", 0, "delta").try(&.as_h?) || {} of String => JSON::Any
          content_source = truthy_value(delta["content"]?) || truthy_value(delta["refusal"]?) ||
                           Support::JSONValue.dig?(data, "choices", 0, "message", "content")
          content, thinking_from_blocks = parse_content_and_thinking(content_source)
          thinking_text = thinking_from_blocks || parse_thinking_text(delta)
          citations = parse_chunk_citations(delta, data)
          if @think_tags
            content, thinking_text, citations = split_chunk_think_tags(content, thinking_text, citations)
          end

          Chunk.new(
            role: "assistant",
            model: Support::JSONValue.string?(data["model"]?),
            content: content,
            citations: citations,
            thinking: Thinking.build(text: thinking_text, signature: parse_thinking_signature(delta)),
            raw_reasoning: accumulate_raw_reasoning(delta),
            tool_calls: parse_tool_calls(delta["tool_calls"]?, parse_arguments: false, stream_keys: true),
            input_tokens: input_tokens(usage),
            output_tokens: output_tokens(usage),
            cache_read_tokens: cache_read_tokens(usage),
            cache_write_tokens: cache_write_tokens(usage),
            thinking_tokens: thinking_tokens(usage),
            server_tool_use: server_tool_use(usage),
            reported_cost: reported_cost(usage),
            finish_reason: parse_finish_reason(JSON::Any.new(data)),
            content_filters: ContentFilters.parse_content_filters(data)
          )
        end

        # The reasoning streamed so far in the provider's own shape, for a
        # dialect that replays it.
        private def accumulate_raw_reasoning(delta : Hash(String, JSON::Any)) : JSON::Any?
          nil
        end

        def stream_remainder : Chunk?
          think_tags = @think_tags
          return unless think_tags

          content, thinking = think_tags.finish
          return unless content || thinking

          Chunk.new(role: "assistant", content: content, thinking: Thinking.build(text: thinking))
        end

        private def split_chunk_think_tags(content : String?, thinking_text : String?,
                                           citations : Array(Citation)) : {String?, String?, Array(Citation)}
          think_tags = @think_tags
          return {content, thinking_text, citations} unless think_tags

          content, thinking_text = think_tags.feed(content, thinking_text)
          {content, thinking_text, offset_citations(citations, think_tags.offset)}
        end

        private def parse_chunk_citations(delta : Hash(String, JSON::Any),
                                          data : Hash(String, JSON::Any)) : Array(Citation)
          annotations = parse_annotations(delta["annotations"]?, nil)
          return annotations unless annotations.empty?

          parse_root_citations(data)
        end

        private def parse_streaming_error(data : String) : {Int32?, String?}?
          error_data = JSON.parse(data)
          fields = error_data.as_h?
          return {nil, stream_error_text(error_data)} unless fields

          error = fields["error"]?
          details = error.try(&.as_h?)
          return {nil, stream_error_text(error)} unless details

          code = details["code"]?
          message = Support::JSONValue.string?(details["message"]?)
          if (status = code.try(&.as_i?)) && (400..599).includes?(status)
            return {status, message}
          end

          known = code.try(&.as_s?).try { |name| ERROR_STATUSES[name]? }
          {known || details["type"]?.try(&.as_s?).try { |type| ERROR_STATUSES[type]? } || 400, message}
        end

        # Ruby's `to_s` of a parsed JSON value.
        private def stream_error_text(value : JSON::Any?) : String
          return "" if value.nil? || value.raw.nil?

          value.as_s? || value.to_json
        end
      end
    end
  end
end
