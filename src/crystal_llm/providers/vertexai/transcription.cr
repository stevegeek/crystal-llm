# ported from lib/ruby_llm/providers/vertexai/transcription.rb @ ruby_llm 2.3.0
require "json"
require "../../protocols/gemini/file_transcription"
require "./gemini"

module CrystalLLM
  module Providers
    class VertexAI < Provider
      # Dedicated transcription models over Vertex AI generateContent.
      #
      # Divergences from ruby_llm:
      # - `render_transcription_payload` is the overload
      #   `Protocols::Gemini::FileTranscription` describes, beside the seam
      #   of that name.
      # - `parse_transcription_response` is public, as the seam is.
      #
      # :nodoc:
      class Transcription < VertexAI::Gemini
        include Protocols::Gemini::FileTranscription

        def render_transcription_options(*, timestamps : Timestamps, format : String? = nil,
                                         streaming : Bool = false) : Payload
          return Payload.new if timestamps.nil?
          unless (timestamps.is_a?(String) || timestamps.is_a?(Symbol)) && timestamps.to_s == "word"
            raise ArgumentError.new("Vertex AI transcription timestamps must be word")
          end

          json(generationConfig: {audioTranscriptionConfig: {wordTimestamp: true}})
        end

        def validate_transcription_request(*, format : String?, speaker_references, temperature : Float64?) : Nil
          super
          return if @config.vertexai_location == "global"

          raise ArgumentError.new(%(Vertex AI dedicated transcription requires vertexai_location = "global"))
        end

        def render_transcription_payload(attachment : Attachment, *, model : String?,
                                         language : CrystalLLM::Transcription::Language?,
                                         speaker_names : Array(String)?, provider_options : Payload,
                                         prompt : String?) : Payload
          config = compact(json(languageCodes: CrystalLLM::Transcription.languages(language),
            customVocabulary: prompt.try { |word| [word] },
            diarization: speaker_names ? true : nil))
          payload = json(contents: [{role: "user", parts: [render_audio_part(attachment)]}],
            generationConfig: {audioTranscriptionConfig: config})
          Support::Utils.deep_merge(payload, provider_options)
        end

        def parse_transcription_response(response : Transport::Response, *,
                                         model : String?) : CrystalLLM::Transcription
          data = response.body
          parts = json_list(dig(data, "candidates", 0, "content", "parts"))
          segments = parts.compact_map { |part| parse_transcription_segment(part) }
          text = parts.compact_map do |part|
            Support::JSONValue.string?(dig(part, "text") || dig(part, "audioTranscription", "text"))
          end.join
          raise_if_transcription_blocked(data, text, response)
          words = segments.flat_map { |segment| segment["words"]?.try(&.as_a?) || [] of JSON::Any }
          CrystalLLM::Transcription.new(**parse_usage(data), text: text, model: model, segments: segments.empty? ? nil : segments,
            words: words.empty? ? nil : words)
        end

        private def parse_transcription_segment(part : JSON::Any) : Hash(String, JSON::Any)?
          transcription = dig(part, "audioTranscription")
          return unless transcription

          words = json_list(dig(transcription, "words")).map do |word|
            JSON::Any.new(parse_transcription_word(word, transcription))
          end
          compact({
            "text"    => dig(part, "text") || dig(transcription, "text") || JSON::Any.new(nil),
            "speaker" => dig(transcription, "speakerLabel") || JSON::Any.new(nil),
            "words"   => JSON::Any.new(words),
          })
        end

        private def parse_transcription_word(word : JSON::Any, transcription : JSON::Any) : Hash(String, JSON::Any)
          compact({
            "word"    => dig(word, "word") || JSON::Any.new(nil),
            "speaker" => dig(transcription, "speakerLabel") || JSON::Any.new(nil),
            "start"   => JSON::Any.new(transcription_offset(dig(word, "startOffset"))),
            "end"     => JSON::Any.new(transcription_offset(dig(word, "endOffset"))),
          })
        end

        # The seconds of an offset such as "0.500s".
        private def transcription_offset(offset : JSON::Any?) : Float64?
          return unless offset

          offset.as_s.rchop("s").to_f64
        end
      end
    end
  end
end
