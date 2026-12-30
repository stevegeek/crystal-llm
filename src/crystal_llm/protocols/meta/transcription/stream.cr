# ported from lib/ruby_llm/protocols/meta/transcription/stream.rb @ ruby_llm 2.3.0
require "json"

module CrystalLLM
  module Protocols
    module Meta
      module Transcription
        # Assembles a transcript from Meta's voice events. Without turns the
        # transcript arrives whole in the final transcript event. With turns
        # each speechComplete carries a turn's final text, and the transcript,
        # speaker, and timing events between speechStart and it belong to the
        # most recently opened turn. Turns can overlap and finish out of order,
        # so each is held until every turn opened before it has finished.
        #
        # :nodoc:
        class Stream
          # A turn between its speechStart and its speechComplete.
          private class Turn
            property start_ms : Int64?
            property end_ms : Int64?
            property speaker : JSON::Any?
            property? complete = false
            property? emitted = false
            property segment : Hash(String, JSON::Any)?
            property event : Hash(String, JSON::Any)?

            def initialize(@start_ms : Int64? = nil)
            end
          end

          @turns = {} of JSON::Any => Turn
          @segments = [] of Hash(String, JSON::Any)
          @latest_ms = 0_i64
          @last_event : Hash(String, JSON::Any)?
          @current_turn : JSON::Any?
          @final_text : String?

          def initialize(*, @model : String?, @provider : String, @config : Configuration, &@block : TranscriptionChunk ->)
          end

          def process(event : Hash(String, JSON::Any)) : Nil
            @latest_ms = {@latest_ms, milliseconds(event["audioProcessedMs"]?) || 0_i64}.max
            @last_event = event
            case Support::JSONValue.string?(event["type"]?)
            when "transcript"     then process_transcript(event)
            when "speechStart"    then open_turn(event)
            when "speaker"        then current_turn.try(&.speaker=(event["label"]?))
            when "speechEnd"      then @turns[turn_id(event)]?.try(&.end_ms=(milliseconds(event["audioProcessedMs"]?)))
            when "speechComplete" then complete_turn(event)
            when "error"          then raise_transcription_error(Support::JSONValue.string?(event["message"]?))
            end
          end

          def finish : CrystalLLM::Transcription
            raise ConnectionError.new("Meta transcription ended before its final transcript") unless complete?

            duration = @latest_ms / 1000.0
            text = @turns.empty? ? @final_text : @segments.join(' ') { |segment| segment["text"].as_s }
            result = CrystalLLM::Transcription.new(text: text, model: @model, duration: duration,
              audio_seconds: duration, segments: @segments.empty? ? nil : @segments)
            @block.call(TranscriptionChunk.new(type: TranscriptionChunk::DONE, text: result.text, raw: @last_event))
            result
          end

          private def process_transcript(event : Hash(String, JSON::Any)) : Nil
            text = transcript(event)
            return finish_transcript(text, event) if Support::JSONValue.truthy?(event["final"]?)
            return if text.empty?

            @block.call(TranscriptionChunk.new(type: TranscriptionChunk::PARTIAL, text: text, raw: event))
          end

          private def finish_transcript(text : String, event : Hash(String, JSON::Any)) : Nil
            @final_text = text
            return if text.empty? || !@turns.empty?

            @block.call(TranscriptionChunk.new(type: TranscriptionChunk::DELTA, delta: text, raw: event))
          end

          private def open_turn(event : Hash(String, JSON::Any)) : Nil
            id = turn_id(event)
            @current_turn = id
            @turns[id] = Turn.new(milliseconds(event["audioProcessedMs"]?))
          end

          private def complete_turn(event : Hash(String, JSON::Any)) : Nil
            id = turn_id(event)
            turn = @turns[id] ||= Turn.new
            text = transcript(event)
            turn.segment = text.empty? ? nil : turn_segment(id, text, turn, event)
            turn.complete = true
            turn.event = event
            emit_completed_turns
          end

          private def emit_completed_turns : Nil
            @turns.each_value do |turn|
              break unless turn.complete?

              emit_turn(turn) unless turn.emitted?
            end
          end

          private def emit_turn(turn : Turn) : Nil
            turn.emitted = true
            segment = turn.segment
            return unless segment

            text = segment["text"].as_s
            delta = @segments.empty? ? text : " #{text}"
            @segments << segment
            @block.call(TranscriptionChunk.new(type: TranscriptionChunk::SEGMENT, delta: delta, segment: segment,
              raw: turn.event))
          end

          private def turn_segment(id : JSON::Any, text : String, turn : Turn,
                                   event : Hash(String, JSON::Any)) : Hash(String, JSON::Any)
            end_ms = turn.end_ms || milliseconds(event["audioProcessedMs"]?)
            segment = {"text" => JSON::Any.new(text), "turnId" => id}
            turn.start_ms.try { |start| segment["start"] = JSON::Any.new(start / 1000.0) }
            end_ms.try { |finish| segment["end"] = JSON::Any.new(finish / 1000.0) }
            turn.speaker.try { |speaker| segment["speaker"] = speaker unless speaker.raw.nil? }
            segment
          end

          private def complete? : Bool
            @turns.each_value.all?(&.complete?) && (!@final_text.nil? || !@segments.empty?)
          end

          private def raise_transcription_error(message : String?) : NoReturn
            raise Error.new("Meta transcription failed", provider: @provider) unless message

            raise Error.new(provider_message: message, provider: @provider, redact: @config.redact_error_messages)
          end

          private def current_turn : Turn?
            @turns[@current_turn]? if @current_turn
          end

          # A turn's id as the events carry it, nil included.
          private def turn_id(event : Hash(String, JSON::Any)) : JSON::Any
            event["turnId"]? || JSON::Any.new(nil)
          end

          private def transcript(event : Hash(String, JSON::Any)) : String
            (Support::JSONValue.string?(event["transcript"]?) || "").strip
          end

          private def milliseconds(value : JSON::Any?) : Int64?
            Support::JSONValue.integer?(value)
          end
        end
      end
    end
  end
end
