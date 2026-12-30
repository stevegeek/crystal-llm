# ported from lib/ruby_llm/providers/openrouter/streaming.rb @ ruby_llm 2.3.0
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

        private def accumulate_raw_reasoning(delta : Hash(String, JSON::Any)) : JSON::Any?
          list = delta["reasoning_details"]?.try(&.as_a?)
          if list && !list.empty?
            reasoning = (@raw_reasoning ||= [] of JSON::Any)
            list.each { |detail| merge_reasoning_detail(reasoning, detail) }
          end

          @raw_reasoning.try { |raw| JSON::Any.new(raw) }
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
