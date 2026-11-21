# ported from lib/ruby_llm/protocols/responses/citation_markers.rb @ ruby_llm 2.2.3
module CrystalLLM
  module Protocols
    class Responses < ChatCompletions
      # Removes the citation markers OpenAI's models write into their text:
      # U+E200, then "cite" and the sources and line locators it cites, each
      # after a U+E202, then U+E201. Only OpenAI's own tools turn them into
      # annotations, so a model that writes them without those tools leaves
      # them in the answer. Model output is untrusted: each character is read
      # once, and an unclosed marker holds back at most MAX_LENGTH characters.
      # A space before a removed marker goes too when punctuation, a space, or
      # the end of the text follows. Only a marker holds a space past the end
      # of a stream chunk, so text keeps its order across content parts.
      # `shift` maps an index into the text as sent onto the text without
      # markers.
      #
      # :nodoc:
      class CitationMarkers
        OPEN       = '\u{E200}'
        CLOSE      = '\u{E201}'
        SEPARATOR  = '\u{E202}'
        MARKS      = {OPEN, CLOSE, SEPARATOR}
        CITE       = "cite"
        REFERENCE  = /\A[A-Za-z0-9_-]*\z/
        SPACE      = ' '
        BOUNDARY   = ".,;:!?)]}"
        MAX_LENGTH = 256

        @held : String? = nil
        @held_at : Int32 = 0
        @seen : Int32 = 0
        @removed : Array({Int32, Int32}) = [] of {Int32, Int32}
        @space_at : Int32? = nil
        @after_marker : Bool = false

        # Returns *text* without its markers, and the markers read from it.
        def self.strip(text : String?) : {String, CitationMarkers}
          markers = new
          {"#{markers.feed(text)}#{markers.finish}", markers}
        end

        def initialize
        end

        # Reads the next piece of text, and returns what can be sent on now:
        # nil when all of it is held back.
        def feed(text : String?) : String?
          return text if text.nil? || text.empty?

          output = String::Builder.new
          text.each_char { |char| read(char, output) }
          settle_space(output, boundary: false) unless @held || @after_marker
          result = output.to_s
          result.empty? ? nil : result
        end

        # Returns the text still held back once the text has ended, or nil.
        def finish : String?
          output = String::Builder.new
          held = take_held
          if held && !citation_prefix?(held)
            release(held, output)
          else
            drop(held) if held
            settle_space(output, boundary: true)
          end
          result = output.to_s
          result.empty? ? nil : result
        end

        # Maps *index*, into the text as it was sent, onto the text without
        # its markers.
        def shift(index : Int) : Int64
          index.to_i64 - @removed.sum { |(position, length)| position < index ? length : 0 }
        end

        # :ditto:
        def shift(index : Nil) : Nil
          nil
        end

        private def read(char : Char, output : String::Builder) : Nil
          if @held
            hold(char, output)
          elsif char == OPEN
            open_marker
          elsif MARKS.includes?(char)
            @removed << {@seen, 1}
          else
            write(char, output)
          end
          @seen += 1
        end

        private def write(char : Char, output : String::Builder) : Nil
          settle_space(output, boundary: boundary?(char))
          if char == SPACE
            @space_at = @seen
          else
            output << char
          end
        end

        private def boundary?(char : Char) : Bool
          char.whitespace? || BOUNDARY.includes?(char)
        end

        private def settle_space(output : String::Builder, *, boundary : Bool) : Nil
          space_at = @space_at
          if space_at && @after_marker && boundary
            @removed << {space_at, 1}
          elsif space_at
            output << SPACE
          end
          @space_at = nil
          @after_marker = false
        end

        private def open_marker : Nil
          @held = OPEN.to_s
          @held_at = @seen
        end

        private def hold(char : Char, output : String::Builder) : Nil
          held = @held || ""
          if char == OPEN
            release(held, output)
            open_marker
          else
            held += char
            @held = held
            return close_marker(output) if char == CLOSE

            take_held.try { |text| release(text, output) } if held.size > MAX_LENGTH
          end
        end

        private def close_marker(output : String::Builder) : Nil
          held = take_held || ""
          complete_marker?(held.rchop(CLOSE)) ? drop(held) : release(held, output)
        end

        private def citation_prefix?(held : String) : Bool
          CITE.starts_with?(held.lchop(OPEN)) || marker?(held)
        end

        private def complete_marker?(held : String) : Bool
          marker?(held) && held.split(SEPARATOR).skip(1).none?(&.empty?)
        end

        private def marker?(held : String) : Bool
          parts = held.lchop(OPEN).split(SEPARATOR)
          word = parts.first? || ""
          return false unless word.ends_with?(CITE) && word.each_char.all? { |char| alphanumeric?(char) }

          parts.skip(1).all?(&.matches?(REFERENCE))
        end

        private def alphanumeric?(char : Char) : Bool
          char.alphanumeric?
        end

        private def take_held : String?
          held = @held
          @held = nil
          held
        end

        private def drop(held : String) : Nil
          @removed << {@held_at, held.size}
          @after_marker = true
        end

        private def release(held : String, output : String::Builder) : Nil
          settle_space(output, boundary: false)
          held.each_char_with_index do |char, index|
            if MARKS.includes?(char)
              @removed << {@held_at + index, 1}
            else
              output << char
            end
          end
        end
      end
    end
  end
end
