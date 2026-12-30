# ported from lib/ruby_llm/protocols/chat_completions/think_tags.rb @ ruby_llm 2.3.0
module CrystalLLM
  module Protocols
    class ChatCompletions < Protocol
      # Splits a <think>...</think> block that opens the content into
      # thinking. Model output is untrusted: each byte is scanned once,
      # without regular expressions, and only a partial tag and a little
      # leading whitespace are ever held back.
      #
      # :nodoc:
      class ThinkTags
        OPEN                   = "<think>"
        CLOSE                  = "</think>"
        MAX_LEADING_WHITESPACE = 64
        WHITESPACE             = [9_u8, 10_u8, 11_u8, 12_u8, 13_u8, 32_u8]

        private enum State
          Start
          Thinking
          Answer
          Off
        end

        # Returns the content, the thinking, and the number of characters
        # removed from the start of *text*.
        def self.split(text : String) : {String?, String?, Int32}
          splitter = new
          content, thinking = splitter.feed(text)
          rest_content, rest_thinking = splitter.finish
          {join(content, rest_content), join(thinking, rest_thinking), splitter.offset}
        end

        def self.join(first : String?, second : String?) : String?
          return second if first.nil? || first.empty?
          return first if second.nil? || second.empty?

          first + second
        end

        @offset : Int32? = nil

        def initialize
          @state = State::Start
          @held = ""
          @seen = 0
        end

        def offset : Int32
          @offset || (@state.start? ? 0 : @seen)
        end

        # Returns the content and the thinking found in *text*.
        def feed(text : String?, explicit_thinking : String? = nil) : {String?, String?}
          return stop(text, explicit_thinking) if explicit_thinking
          return {text, nil} if text.nil? || text.empty? || @state.off?

          @seen += text.size
          case @state
          when .start?    then feed_start(text)
          when .thinking? then feed_thinking(text)
          else                 feed_answer(text)
          end
        end

        def finish : {String?, String?}
          stop(nil, nil)
        end

        private def stop(text : String?, thinking : String?) : {String?, String?}
          held = take_held
          state = @state
          @offset ||= offset
          @state = State::Off
          return {presence(self.class.join(held, text)), thinking} if state.start?

          {text, presence(self.class.join(held, thinking))}
        end

        private def feed_start(text : String) : {String?, String?}
          buffer = with_held(text)
          leading = whitespace_length(buffer, MAX_LEADING_WHITESPACE + 1)
          if leading <= MAX_LEADING_WHITESPACE
            body = buffer.byte_slice(leading)
            return open_block(body) if body.starts_with?(OPEN)
            return hold(buffer) if OPEN.starts_with?(body)
          end

          @state = State::Off
          @offset = 0
          {buffer, nil}
        end

        private def open_block(body : String) : {String?, String?}
          @state = State::Thinking
          feed_thinking(body.byte_slice(OPEN.bytesize))
        end

        private def feed_thinking(text : String) : {String?, String?}
          buffer = with_held(text)
          close = buffer.byte_index(CLOSE)
          return close_block(buffer, close) if close

          kept = partial_close_length(buffer)
          @held = buffer.byte_slice(buffer.bytesize - kept, kept)
          {nil, presence(buffer.byte_slice(0, buffer.bytesize - kept))}
        end

        private def close_block(buffer : String, close : Int32) : {String?, String?}
          @state = State::Answer
          content, _ = feed_answer(buffer.byte_slice(close + CLOSE.bytesize))
          {content, presence(buffer.byte_slice(0, close))}
        end

        private def feed_answer(text : String) : {String?, String?}
          leading = whitespace_length(text, text.bytesize)
          return {nil, nil} if leading == text.bytesize

          answer = text.byte_slice(leading)
          @state = State::Off
          @offset = @seen - answer.size
          {answer, nil}
        end

        private def whitespace_length(text : String, limit : Int32) : Int32
          length = 0
          while length < limit && (byte = text.byte_at?(length)) && WHITESPACE.includes?(byte)
            length += 1
          end
          length
        end

        private def partial_close_length(buffer : String) : Int32
          (CLOSE.bytesize - 1).downto(1).find { |length| buffer.ends_with?(CLOSE.byte_slice(0, length)) } || 0
        end

        private def hold(buffer : String) : {String?, String?}
          @held = buffer
          {nil, nil}
        end

        private def with_held(text : String) : String
          return text if @held.empty?

          take_held + text
        end

        private def take_held : String
          held = @held
          @held = ""
          held
        end

        private def presence(text : String?) : String?
          return if text.nil? || text.empty?

          text
        end
      end
    end
  end
end
