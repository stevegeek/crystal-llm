# ported from lib/ruby_llm/chat/timing.rb @ ruby_llm 2.3.0
module CrystalLLM
  class Chat
    # Measures one model call for the `chat.crystal_llm` event, from when its
    # request goes out. A chunk counts only when it carries output: text,
    # thinking, tool calls, provider-run tool calls, or files.
    #
    # Divergence: specs replace `Timing.clock`, where ruby_llm's stub
    # `Process.clock_gettime`.
    #
    # :nodoc:
    class Timing
      private EPOCH = Time.instant

      # Returns the seconds of a clock that only moves forward.
      class_property clock : Proc(Float64) = -> { (Time.instant - EPOCH).total_seconds }

      @started : Float64
      @paused = 0.0
      @first_output : Float64?
      @finish : Float64?

      def initialize
        @started = now
      end

      def start : Nil
        @started = now
        @paused = 0.0
      end

      # Runs the block outside the measured time.
      def pause(&)
        paused_at = now
        begin
          yield
        ensure
          @paused += now - paused_at
        end
      end

      def chunk(chunk : CrystalLLM::Chunk) : Nil
        @first_output ||= now - @paused if output?(chunk)
      end

      def finish : Float64
        @finish ||= now - @paused
      end

      def record(event : Support::Instrumentation::Payload, tokens : Tokens?) : Nil
        elapsed = finish - @started
        if first_output = @first_output
          event["time_to_first_chunk"] = first_output - @started
        end
        output = tokens.try(&.output)
        event["output_tokens_per_second"] = output / elapsed if output && output > 0 && elapsed > 0
      end

      private def output?(chunk : CrystalLLM::Chunk) : Bool
        !chunk.content.to_s.empty? || !chunk.thinking.try(&.text).to_s.empty? ||
          chunk.tool_call? || !chunk.server_tool_calls.empty? || !chunk.attachments.empty?
      end

      private def now : Float64
        Timing.clock.call
      end
    end
  end
end
