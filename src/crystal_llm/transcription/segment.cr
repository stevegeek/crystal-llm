# ported from lib/ruby_llm/transcription/segment.rb @ ruby_llm 2.2.3
require "json"

module CrystalLLM
  class Transcription
    # A timed piece of a transcript: an entry of `Transcription#segments` or
    # `Transcription#words`, or the `TranscriptionChunk#segment` a stream
    # completed. Readers cover what providers share; `#[]` and `#to_h` reach
    # the rest under the provider's own field names.
    #
    #     transcription.segments.try &.each do |segment|
    #       puts "#{segment.speaker} at #{segment.start}s: #{segment.text}"
    #     end
    class Segment
      include Support::Inspectable

      @attributes : Hash(String, JSON::Any)

      # :nodoc:
      def self.wrap(segments : Nil) : Nil
        nil
      end

      # :nodoc:
      def self.wrap(segments : JSON::Any) : Array(Segment)?
        segments.as_a?.try { |list| wrap(list) }
      end

      # :nodoc:
      def self.wrap(segments : Enumerable) : Array(Segment)
        segments.map { |segment| segment.is_a?(Segment) ? segment : new(segment) }.to_a
      end

      # :nodoc:
      def initialize(attributes : Hash(String, JSON::Any))
        @attributes = attributes.dup
      end

      # :nodoc:
      def initialize(attributes : JSON::Any)
        @attributes = attributes.as_h.dup
      end

      # :nodoc:
      def initialize(attributes : Hash | NamedTuple)
        @attributes = Support::JSONValue.any(attributes).as_h
      end

      # :nodoc:
      def self.new(segment : Segment) : Segment
        new(segment.to_h)
      end

      # The spoken text, or nil when the provider reports none.
      def text : String?
        string("text") || string("word") || string("transcript")
      end

      # The speaker label, or nil on models that do not separate speakers.
      def speaker : String?
        string("speaker") || string("speaker_id")
      end

      # When the text starts, in seconds from the start of the audio.
      def start : Float64?
        Support::JSONValue.float?(self["start"])
      end

      # When the text ends, in seconds from the start of the audio.
      def end : Float64?
        Support::JSONValue.float?(self["end"])
      end

      # Returns the provider's field named *key*, a String or Symbol, or nil
      # when the provider sent none.
      def [](key : String | Symbol) : JSON::Any?
        Support::JSONValue.presence(@attributes[key.to_s]?)
      end

      # Returns the provider's field named *key* the way `Hash#fetch` does.
      def fetch(key : String | Symbol) : JSON::Any
        @attributes.fetch(key.to_s) { raise KeyError.new("Missing hash key: #{key.to_s.inspect}") }
      end

      # :ditto:
      def fetch(key : String | Symbol, default)
        @attributes.fetch(key.to_s, default)
      end

      # :ditto:
      def fetch(key : String | Symbol, &)
        @attributes.fetch(key.to_s) { |name| yield name }
      end

      # Returns true when the provider sent a field named *key*.
      def key?(key : String | Symbol) : Bool
        @attributes.has_key?(key.to_s)
      end

      # :ditto:
      def has_key?(key : String | Symbol) : Bool
        key?(key)
      end

      # Returns the provider's fields as a Hash with String keys.
      def to_h : Hash(String, JSON::Any)
        @attributes.dup
      end

      # :ditto:
      def to_hash : Hash(String, JSON::Any)
        to_h
      end

      # Returns true for a Segment or Hash holding the same fields.
      def ==(other : Segment) : Bool
        to_h == other.to_h
      end

      # :ditto:
      def ==(other : Hash | NamedTuple) : Bool
        to_h == Support::JSONValue.any(other).as_h
      end

      # :ditto:
      def ==(other : JSON::Any) : Bool
        other.as_h?.try { |hash| to_h == hash } || false
      end

      def_hash @attributes

      private def string(key : String) : String?
        self[key].try { |value| Support::JSONValue.string?(value) }
      end

      # :nodoc:
      def inspect_attributes
        {text: text, speaker: speaker, start: start, end: self.end}
      end
    end
  end
end
