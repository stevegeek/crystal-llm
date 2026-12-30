# ported from lib/ruby_llm/protocols/elevenlabs/transcription.rb @ ruby_llm 2.3.0
require "json"

module CrystalLLM
  module Protocols
    class ElevenLabs < Protocol
      # Transcription dialect for the ElevenLabs speech-to-text API. The
      # request is multipart with the model id in the form, and giving
      # speaker names turns on diarization and caps the speaker count at
      # the number of names.
      module Transcription
        def render_transcription_options(*, timestamps : Timestamps, format : String? = nil,
                                         streaming : Bool = false) : Payload
          return Payload.new if timestamps.nil?

          value = timestamps.to_s
          allowed = streaming ? %w[word] : %w[none word character]
          unless allowed.includes?(value) && (format.nil? || format == value)
            raise ArgumentError.new(
              "ElevenLabs timestamps must be #{allowed.join(", ")} and match format when provided")
          end

          streaming ? json(include_timestamps: true) : json(timestamps_granularity: value)
        end

        def rejected_options(operation : String) : Array(String)
          operation == "transcribe" ? %w[prompt speaker_references] : super
        end

        def render_transcription_payload(file_part : Transport::Multipart::FilePart, *, model : String?,
                                         language : CrystalLLM::Transcription::Language?, format : String? = nil,
                                         speaker_names : Array(String)? = nil,
                                         speaker_references : Array(Attachment)? = nil,
                                         provider_options : Payload = Payload.new, prompt : String? = nil,
                                         temperature : Float64? = nil) : Body
          payload = Transport::Multipart::Form.new
          payload["model_id"] = model unless model.nil?
          payload["file"] = file_part
          payload["language_code"] = CrystalLLM::Transcription.language_field(language) unless language.nil?
          payload["temperature"] = temperature unless temperature.nil?
          payload["timestamps_granularity"] = format unless format.nil?

          if speaker_names
            payload["diarize"] = true
            payload["num_speakers"] = speaker_names.size unless speaker_names.empty?
          end

          provider_options.each { |name, value| payload[name] = Transport::Multipart.from_json(value) }
          payload
        end

        def transcription_url : String
          "v1/speech-to-text"
        end

        def parse_transcription_response(response : Transport::Response, *,
                                         model : String?) : CrystalLLM::Transcription
          data = response.body
          duration = Support::JSONValue.float?(Support::JSONValue.dig?(data, "audio_duration_secs"))

          CrystalLLM::Transcription.new(
            text: Support::JSONValue.string?(Support::JSONValue.dig?(data, "text")),
            model: model,
            language: Support::JSONValue.string?(Support::JSONValue.dig?(data, "language_code")),
            duration: duration,
            audio_seconds: duration,
            words: Support::JSONValue.dig?(data, "words")
          )
        end
      end
    end
  end
end
