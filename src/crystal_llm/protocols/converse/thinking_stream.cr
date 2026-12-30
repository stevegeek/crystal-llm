# ported from lib/ruby_llm/protocols/converse/thinking_stream.rb @ ruby_llm 2.3.0
require "base64"
require "json"

module CrystalLLM
  module Protocols
    class Converse < Protocol
      # Rebuilds the reasoning blocks of a ConverseStream response, so they
      # replay as the response sent them.
      #
      # :nodoc:
      class ThinkingStream
        def initialize
          @blocks = {} of Int64 => Hash(String, JSON::Any)
        end

        def add(event : Hash(String, JSON::Any)) : Nil
          @blocks.clear if event.has_key?("messageStart")
          part = event["contentBlockStart"]?.try(&.as_h?) || event["contentBlockDelta"]?.try(&.as_h?) || event
          index = Support::JSONValue.integer?(part["contentBlockIndex"]?)
          return if index.nil?

          if start = Support::JSONValue.dig?(part, "start", "reasoningContent").try(&.as_h?)
            @blocks[index] = Support::Utils.deep_dup(start)
          end
          if delta = Support::JSONValue.dig?(part, "delta", "reasoningContent").try(&.as_h?)
            append_delta(index, delta)
          end
        end

        def raw_reasoning : JSON::Any?
          return if @blocks.empty?

          blocks = @blocks.to_a.sort_by(&.[0]).map do |(_, content)|
            JSON::Any.new({"reasoningContent" => JSON::Any.new(content)})
          end
          JSON::Any.new({"converse" => JSON::Any.new(blocks)})
        end

        private def append_delta(index : Int64, delta : Hash(String, JSON::Any)) : Nil
          block = (@blocks[index] ||= {} of String => JSON::Any)
          if redacted = delta["redactedContent"]?
            append_redacted(block, Support::JSONValue.string?(redacted).to_s)
          else
            text = block["reasoningText"]?.try(&.as_h?) || {"text" => JSON::Any.new("")}
            source = delta["reasoningText"]?.try(&.as_h?) || delta
            source.select("text", "signature").each do |key, value|
              text[key] = JSON::Any.new("#{Support::JSONValue.string?(text[key]?)}#{Support::JSONValue.string?(value)}")
            end
            block["reasoningText"] = JSON::Any.new(text)
          end
        end

        private def append_redacted(block : Hash(String, JSON::Any), data : String) : Nil
          existing = Support::JSONValue.string?(block["redactedContent"]?)
          block["redactedContent"] = if existing
                                       JSON::Any.new(Base64.strict_encode(concat(Base64.decode(existing), Base64.decode(data))))
                                     else
                                       JSON::Any.new(data)
                                     end
        end

        private def concat(first : Bytes, second : Bytes) : Bytes
          joined = Bytes.new(first.size + second.size)
          first.copy_to(joined)
          second.copy_to(joined + first.size)
          joined
        end
      end
    end
  end
end
