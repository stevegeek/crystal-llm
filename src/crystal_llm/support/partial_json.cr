# ported from lib/ruby_llm/support/partial_json.rb @ ruby_llm 2.3.0
require "json"
require "string_scanner"

module CrystalLLM
  module Support
    # Reads JSON that a stream has cut off part way through. Open objects,
    # arrays, and strings close where the text ends, a number keeps the digits
    # that arrived, and a key whose value hasn't started, or a literal half
    # written, is left out. Returns nil for text that is not JSON, has no
    # value yet, or nests deeper than MAX_NESTING.
    #
    #     PartialJSON.parse(%({"name": "Ali)) # => {"name" => "Ali"}
    #
    # Divergence: the value is a `JSON::Any`, so a text that is the JSON
    # `null` reads as a `JSON::Any` holding nil rather than as nil.
    #
    # :nodoc:
    class PartialJSON
      class Invalid < Exception; end

      MAX_NESTING = 100
      LITERALS    = {"true" => JSON::Any.new(true), "false" => JSON::Any.new(false), "null" => JSON::Any.new(nil)}

      # Possessive, so a long string cannot exhaust the regex engine.
      STRING      = /"(?:[^"\\]++|\\.)*+"/m
      OPEN_STRING = /"(?:[^"\\]++|\\.)*+/m

      NUMBER_PREFIX        = /-?(?:\d+(?:\.(?:\d+(?:[eE][+-]?\d*)?)?|[eE][+-]?\d*)?)?/
      NUMBER               = /\A-?\d+(?:\.\d+)?(?:[eE][+-]?\d+)?/
      WHOLE_NUMBER         = /\A-?\d+(?:\.\d+)?(?:[eE][+-]?\d+)?\z/
      TRAILING_ESCAPE      = /\\u[0-9a-fA-F]{0,3}\z/
      TRAILING_HIGH        = /\\u[dD][89abAB][0-9a-fA-F]{2}\z/
      TRAILING_BACKSLASHES = /\\+\z/

      def self.parse(text : String) : JSON::Any?
        new(text).parse if text.valid_encoding?
      end

      def initialize(text : String)
        @scanner = StringScanner.new(text)
        @depth = 0
      end

      def parse : JSON::Any?
        value = read_value
        value if value && at_end?
      rescue Invalid | JSON::ParseException
        nil
      end

      # Returns nil where the value has not started.
      private def read_value : JSON::Any?
        skip_space
        case @scanner.peek(1)
        when "{"       then read_object
        when "["       then read_array
        when "\""      then JSON::Any.new(read_string)
        when /\A[-\d]/ then read_number
        else                read_literal
        end
      end

      private def read_object : JSON::Any
        object = {} of String => JSON::Any
        read_container(/\}/) { read_member(object) }
        JSON::Any.new(object)
      end

      private def read_array : JSON::Any
        array = [] of JSON::Any
        read_container(/\]/) { read_value.try { |value| array << value } }
        JSON::Any.new(array)
      end

      private def read_container(close : Regex, &) : Nil
        @scanner.skip(/./)
        @depth += 1
        raise Invalid.new if @depth > MAX_NESTING

        unless at_end? || @scanner.skip(close)
          loop do
            yield
            break if at_end? || @scanner.skip(close)
            raise Invalid.new unless @scanner.skip(/,/)
          end
        end
        @depth -= 1
      end

      private def read_member(object : Hash(String, JSON::Any)) : Nil
        return if at_end?
        raise Invalid.new unless @scanner.peek(1) == "\""

        key = read_string
        return if at_end?
        raise Invalid.new unless @scanner.skip(/:/)

        read_value.try { |value| object[key] = value }
      end

      private def read_string : String
        if text = @scanner.scan(STRING)
          return JSON.parse(text).as_s
        end

        text = without_unfinished_escape(@scanner.scan(OPEN_STRING) || raise Invalid.new)
        @scanner.terminate
        JSON.parse("#{text}\"").as_s
      end

      # Drops an escape the text ends inside of: a lone backslash, a `\u` with
      # too few digits, and the first half of a surrogate pair.
      private def without_unfinished_escape(text : String) : String
        text = text.rchop if odd_backslashes?(text)
        text = drop_escape(text, TRAILING_ESCAPE)
        drop_escape(text, TRAILING_HIGH)
      end

      private def drop_escape(text : String, pattern : Regex) : String
        match = text.match(pattern)
        return text unless match

        # The backslash opens an escape only when it is not itself escaped.
        odd_backslashes?("#{match.pre_match}\\") ? match.pre_match : text
      end

      private def odd_backslashes?(text : String) : Bool
        text[TRAILING_BACKSLASHES]?.try(&.size.odd?) || false
      end

      private def read_number : JSON::Any?
        token = @scanner.scan(NUMBER_PREFIX) || raise Invalid.new
        return JSON.parse(token) if token.matches?(WHOLE_NUMBER)
        raise Invalid.new unless @scanner.eos?

        token[NUMBER]?.try { |digits| JSON.parse(digits) }
      end

      private def read_literal : JSON::Any?
        token = @scanner.scan(/[a-z]*/) || ""
        LITERALS[token]?.try { |value| return value }
        raise Invalid.new unless @scanner.eos? && LITERALS.keys.any?(&.starts_with?(token))

        nil
      end

      private def at_end? : Bool
        skip_space
        @scanner.eos?
      end

      private def skip_space : Nil
        @scanner.skip(/[ \t\r\n]*/)
      end
    end
  end
end
