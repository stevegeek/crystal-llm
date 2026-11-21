# ported from lib/ruby_llm/transcription_chunk.rb @ ruby_llm 2.2.3
module CrystalLLM
  # A TranscriptionChunk is one event from a streaming transcription.
  # `CrystalLLM.transcribe` yields these to its block as the provider
  # transcribes the audio, then returns the final Transcription.
  #
  #     CrystalLLM.transcribe("meeting.wav", model: "gpt-4o-transcribe") do |chunk|
  #       print chunk.delta if chunk.delta?
  #     end
  class TranscriptionChunk
    include Support::Inspectable

    # Text deltas, arriving as the model transcribes.
    DELTA = "delta"

    # A tentative transcript that may change before its segment completes.
    PARTIAL = "partial"

    # A completed segment, on models that return timed or diarized segments.
    SEGMENT = "segment"

    # The final event, carrying the complete transcript.
    DONE = "done"

    # The event type: "delta", "partial", "segment", or "done", or nil for a
    # provider event CrystalLLM does not normalize.
    getter type : String?

    # The text added by this event, or nil for events that add no text.
    getter delta : String?

    # The transcript for a partial event or the complete final transcript.
    getter text : String?

    # The `Transcription::Segment` this event completed, or nil. Diarization
    # models label each segment with a speaker.
    getter segment : Transcription::Segment?

    # The parsed provider event, for fields CrystalLLM does not normalize.
    getter raw : JSON::Any?

    # :nodoc:
    def initialize(*, type : String | Symbol | Nil, @delta : String? = nil, @text : String? = nil, segment = nil,
                   raw = nil)
      @type = type.try(&.to_s)
      @segment = segment.nil? ? nil : Transcription::Segment.new(segment)
      @raw = raw.nil? ? nil : Support::JSONValue.any(raw)
    end

    # Whether this event carries a text delta.
    def delta? : Bool
      !delta.nil?
    end

    # Whether this is a tentative transcript, replacing the previous partial.
    def partial? : Bool
      type == PARTIAL
    end

    # Whether this event completed a segment.
    def segment? : Bool
      !segment.nil?
    end

    # Whether this is the final event of the transcription.
    def done? : Bool
      type == DONE
    end

    # :nodoc:
    def inspect_attributes
      {type: type, delta: delta, text: text, segment: segment}
    end
  end
end
