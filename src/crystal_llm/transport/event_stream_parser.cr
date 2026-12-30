# ported from lib/ruby_llm/transport/event_stream_parser.rb @ ruby_llm 2.3.0
module CrystalLLM
  module Transport
    # Interprets a text/event-stream as the HTML standard describes, fed in
    # whatever pieces the network delivers. Each dispatched event is yielded
    # as its type, data, and last event ID. The last event ID and the
    # reconnection time the server asked for stay readable between events.
    # The standard ignores a line that names no known field; `on_unknown_line`
    # receives each one, undecoded, for a caller that wants to look at it.
    #
    #     parser = Transport::EventStreamParser.new
    #     parser.feed(chunk) { |type, data, id| ... }
    #
    # :nodoc:
    class EventStreamParser
      BOM   = Bytes[0xEF, 0xBB, 0xBF]
      CR    = 13_u8
      LF    = 10_u8
      SPACE = 32_u8
      COLON = 58_u8

      getter last_event_id : String = ""
      getter reconnection_time : Int64? = nil

      def initialize(*, @on_unknown_line : Proc(Bytes, Nil)? = nil)
        @buffer = Bytes.empty
        @position = 0
        @searched = 0
        @data = String::Builder.new
        @data_empty = true
        @event_type = ""
        @id_buffer = ""
        @started = false
        @after_cr = false
      end

      def feed(chunk : Bytes, & : String, String, String ->) : Nil
        compact
        append(chunk)
        return unless start

        skip_line_feed_after_carriage_return
        while index = line_break_index
          line = @buffer[@position, index - @position]
          @position = @searched = line_end(index)
          process_line(line) { |type, data, id| yield type, data, id }
        end
        @searched = @buffer.size
      end

      def feed(chunk : String, & : String, String, String ->) : Nil
        feed(chunk.to_slice) { |type, data, id| yield type, data, id }
      end

      # Reads a last line the stream ended without a line break. It can't
      # complete an event, which needs a blank line after it.
      def finish : Nil
        return if @position >= @buffer.size

        line = @buffer[@position, @buffer.size - @position]
        @position = @searched = @buffer.size
        process_line(line) { }
      end

      private def compact : Nil
        return if @position.zero?

        @buffer = @buffer[@position, @buffer.size - @position]
        @searched -= @position
        @position = 0
      end

      private def append(chunk : Bytes) : Nil
        return if chunk.empty?

        joined = Bytes.new(@buffer.size + chunk.size)
        @buffer.copy_to(joined)
        chunk.copy_to(joined + @buffer.size)
        @buffer = joined
      end

      # The stream decodes as UTF-8, which drops one byte order mark at its
      # very start, so the first bytes wait until they can be told apart.
      private def start : Bool
        return true if @started
        return false if @buffer.size < BOM.size && BOM[0, @buffer.size] == @buffer

        @position = @searched = BOM.size if @buffer.size >= BOM.size && @buffer[0, BOM.size] == BOM
        @started = true
      end

      # A carriage return that ended the previous piece may be the first
      # half of a CRLF pair.
      private def skip_line_feed_after_carriage_return : Nil
        return unless @after_cr && @buffer.size > @position

        @after_cr = false
        @position = @searched = @position + 1 if @buffer[@position] == LF
      end

      private def line_break_index : Int32?
        index = @searched
        while index < @buffer.size
          byte = @buffer[index]
          return index if byte == CR || byte == LF

          index += 1
        end
        nil
      end

      private def line_end(index : Int32) : Int32
        return index + 1 unless @buffer[index] == CR
        return index + 2 if index + 1 < @buffer.size && @buffer[index + 1] == LF

        @after_cr = index + 1 == @buffer.size
        index + 1
      end

      private def process_line(line : Bytes, & : String, String, String ->) : Nil
        if line.empty?
          dispatch { |type, data, id| yield type, data, id }
          return
        end
        return if line[0] == COLON

        colon = line.index(COLON)
        return process_field(line, Bytes.empty, line) unless colon

        offset = colon + 1 < line.size && line[colon + 1] == SPACE ? colon + 2 : colon + 1
        process_field(line[0, colon], line[offset, line.size - offset], line)
      end

      private def process_field(field : Bytes, value : Bytes, line : Bytes) : Nil
        case String.new(field)
        when "event"
          @event_type = decode(value)
        when "data"
          @data << decode(value) << '\n'
          @data_empty = false
        when "id"
          @id_buffer = decode(value) unless value.includes?(0_u8)
        when "retry"
          if !value.empty? && value.all? { |byte| 48_u8 <= byte <= 57_u8 }
            String.new(value).to_i64?.try { |time| @reconnection_time = time }
          end
        else
          @on_unknown_line.try(&.call(line))
        end
      end

      private def dispatch(& : String, String, String ->) : Nil
        @last_event_id = @id_buffer
        empty = @data_empty
        data = @data.to_s
        type = @event_type
        @data = String::Builder.new
        @data_empty = true
        @event_type = ""
        return if empty

        yield type.empty? ? "message" : type, data.rchop('\n'), @last_event_id
      end

      private def decode(bytes : Bytes) : String
        String.new(bytes).scrub
      end
    end
  end
end
