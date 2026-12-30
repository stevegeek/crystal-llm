# ported from lib/ruby_llm/protocol/paused_turns.rb @ ruby_llm 2.3.0
module CrystalLLM
  class Protocol
    # A provider can end a response before the model's turn is over, with
    # finish reason "pause_turn", and expects the conversation back with that
    # response appended to continue it. The responses are merged into the
    # single Message the caller sees. An includer defines
    # `segment_raw_content(segment : Message) : JSON::Any`.
    #
    # :nodoc:
    module PausedTurns
      # How many times a paused turn is automatically continued before
      # CrystalLLM returns what it has.
      MAX_CONTINUATIONS = 8

      @continuing_turn = false

      def complete(messages : Array(Message), **options) : Message
        segments = [] of Message
        current_messages = messages

        MAX_CONTINUATIONS.times do
          @continuing_turn = !segments.empty?
          message = super(current_messages, **options)
          segments << message
          break unless message.finish_reason == "pause_turn"

          current_messages = current_messages + [message]
        end

        merge_turn_segments(segments)
      end

      private def merge_turn_segments(segments : Array(Message)) : Message
        return segments.first if segments.size == 1

        final = segments.last
        Message.new(
          role: "assistant",
          content: segments.compact_map(&.content).join,
          citations: merge_citations(segments),
          server_tool_calls: segments.flat_map(&.server_tool_calls),
          content_filters: segments.flat_map(&.content_filters),
          raw_content: merge_raw_content(segments),
          thinking: merge_thinking(segments),
          tool_calls: merge_tool_calls(segments),
          tokens: Tokens.aggregate(segments.map(&.tokens)),
          finish_reason: final.finish_reason,
          model: final.model,
          raw: final.raw
        )
      end

      # A signature covers one segment's thinking, so joined text carries
      # none; replay sends each segment's own blocks from raw_content.
      private def merge_thinking(segments : Array(Message)) : Thinking?
        thoughts = segments.compact_map(&.thinking)
        return thoughts.first? if thoughts.size <= 1

        texts = thoughts.compact_map(&.text)
        Thinking.build(text: texts.empty? ? nil : texts.join)
      end

      private def merge_citations(segments : Array(Message)) : Array(Citation)
        offset = 0_i64
        segments.flat_map do |segment|
          citations = segment.citations.map { |citation| offset_citation(citation, offset) }
          offset += segment.content.to_s.size
          citations
        end
      end

      private def offset_citation(citation : Citation, offset : Int64) : Citation
        start_index = citation.start_index
        end_index = citation.end_index
        return citation unless start_index && end_index

        Citation.from_h(citation.to_h.merge({
          "start_index" => JSON::Any.new(start_index + offset),
          "end_index"   => JSON::Any.new(end_index + offset),
        }))
      end

      private def merge_raw_content(segments : Array(Message)) : JSON::Any?
        return unless segments.any?(&.raw_content)

        blocks = segments.flat_map do |segment|
          content = segment.raw_content || segment_raw_content(segment)
          content.as_a? || [content]
        end
        JSON::Any.new(blocks)
      end

      private def merge_tool_calls(segments : Array(Message)) : Hash(ToolCall::Collection::Key, ToolCall)?
        merged = {} of ToolCall::Collection::Key => ToolCall
        segments.each { |segment| merged.merge!(segment.tool_calls.to_h) }
        merged.empty? ? nil : merged
      end
    end
  end
end
