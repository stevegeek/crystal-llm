# ported from lib/ruby_llm/chat/tool_call_ids.rb @ ruby_llm 2.2.3
require "digest/sha256"
require "json"
require "uuid"

module CrystalLLM
  class Chat
    # Gives the tool calls of a response ids of our own, so that two
    # providers (or two requests) cannot hand out the same one.
    #
    # :nodoc:
    class ToolCallIds
      def self.answer(result : Message, messages : Array(Message)) : Message
        calls = unanswered(messages)
        call = calls.find { |candidate| candidate.id == result.tool_call_id } ||
               calls.reverse.find { |candidate| candidate.provider_call_id == result.provider_call_id }
        call ? result.with_tool_call_id(call.id) : result
      end

      private def self.unanswered(messages : Array(Message)) : Array(ToolCall)
        answered = messages.select(&.tool_result?).map(&.tool_call_id).to_set
        messages.select(&.tool_call?).flat_map(&.tool_calls.to_a)
          .reject { |call| answered.includes?(call.id) }
      end

      @ids = {} of String => String
      @namespace : Array(JSON::Any)?

      # *namespace* holds JSON values (Strings, integers, ...), kept as
      # they are: `["openai", "batch_1", 0]` derives the ids ruby_llm
      # derives from the same parts.
      def initialize(*, namespace : Enumerable? = nil)
        @namespace = namespace.try(&.map { |part| Support::JSONValue.any(part) }.to_a)
      end

      def assign(message : Message) : Message
        return message unless message.tool_call?

        calls = message.tool_calls.transform_values do |call|
          provider_call_id = call.provider_call_id
          provider_call_id ? call.with_id(id_for(provider_call_id)) : call
        end
        calls = ToolCall.index(calls.values) unless message.is_a?(Chunk)
        message.with_tool_calls(calls)
      end

      private def id_for(id : String) : String
        @ids[id] ||= if namespace = @namespace
                       Digest::SHA256.hexdigest((namespace + [JSON::Any.new(id)]).to_json)
                     else
                       UUID.random.to_s
                     end
      end
    end
  end
end
