# ported from lib/ruby_llm/providers/openrouter/streaming.rb @ ruby_llm 2.2.3
require "json"

module CrystalLLM
  module Providers
    class OpenRouter < Provider
      # Streaming methods of the OpenRouter API integration.
      #
      # Divergence from ruby_llm: a reasoning detail that is not an object is
      # kept as it came.
      module Streaming
        ACCUMULATED_REASONING_KEYS = %w[text data summary]

        @raw_reasoning : Array(JSON::Any)? = nil

        def build_chunk(data : Hash(String, JSON::Any)) : Chunk
          usage = data["usage"]?.try(&.as_h?) || {} of String => JSON::Any
          delta = Support::JSONValue.dig?(data, "choices", 0, "delta").try(&.as_h?) || {} of String => JSON::Any

          Chunk.new(
            role: "assistant",
            model: Support::JSONValue.string?(data["model"]?),
            content: (truthy_value(delta["content"]?) || delta["refusal"]?).try(&.as_s?),
            citations: parse_chunk_citations(delta, data),
            thinking: Thinking.build(
              text: parse_thinking_text(delta),
              signature: parse_thinking_signature(delta)
            ),
            raw_reasoning: accumulate_raw_reasoning(delta["reasoning_details"]?),
            tool_calls: parse_tool_calls(delta["tool_calls"]?, parse_arguments: false, stream_keys: true),
            input_tokens: input_tokens(usage),
            output_tokens: output_tokens(usage),
            cache_read_tokens: cache_read_tokens(usage),
            cache_write_tokens: cache_write_tokens(usage),
            thinking_tokens: thinking_tokens(usage),
            server_tool_use: server_tool_use(usage),
            reported_cost: reported_cost(usage),
            finish_reason: normalize_finish_reason(Support::JSONValue.dig?(data, "choices", 0, "finish_reason"))
          )
        end

        private def accumulate_raw_reasoning(details : JSON::Any?) : JSON::Any?
          list = details.try(&.as_a?)
          if list && !list.empty?
            reasoning = (@raw_reasoning ||= [] of JSON::Any)
            list.each { |detail| merge_reasoning_detail(reasoning, detail) }
          end

          @raw_reasoning.try { |reasoning| JSON::Any.new(reasoning) }
        end

        private def merge_reasoning_detail(reasoning : Array(JSON::Any), detail : JSON::Any) : Nil
          fields = detail.as_h?
          target = fields ? reasoning_detail_target(reasoning, fields) : nil
          unless fields && target
            reasoning << (fields ? JSON::Any.new(fields.dup) : detail)
            return
          end

          fields.each do |key, value|
            addition = value.as_s?
            existing = target[key]?
            text = existing.try(&.as_s?)
            if addition && text && ACCUMULATED_REASONING_KEYS.includes?(key)
              target[key] = JSON::Any.new(text + addition)
            elsif existing.nil? || existing.raw.nil?
              target[key] = value
            end
          end
        end

        private def reasoning_detail_target(reasoning : Array(JSON::Any),
                                            detail : Hash(String, JSON::Any)) : Hash(String, JSON::Any)?
          index = truthy_value(detail["index"]?)
          return nil unless index

          reasoning.each do |entry|
            fields = entry.as_h?
            return fields if fields && fields["index"]? == index && fields["type"]? == detail["type"]?
          end
          nil
        end
      end
    end
  end
end
