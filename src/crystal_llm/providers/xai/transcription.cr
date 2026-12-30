# ported from lib/ruby_llm/providers/xai/transcription.rb @ ruby_llm 2.3.0
require "json"

module CrystalLLM
  module Providers
    class XAI < Provider
      # Transcription dialect for the xAI Voice API. The /v1/stt endpoint is
      # multipart with the audio file last in the form; requesting speaker
      # labels turns on diarization, which labels each word with a numeric
      # speaker index.
      module Transcription
        # grok-stt is the registry's name for the service; the API has its own.
        MODEL_IDS = {"grok-stt" => "grok-voice-transcribe-2.0"}

        def render_transcription_options(*, timestamps : Protocol::Timestamps, format : String? = nil,
                                         streaming : Bool = false) : Protocol::Payload
          if timestamps.nil? || ((timestamps.is_a?(String) || timestamps.is_a?(Symbol)) && timestamps.to_s == "word")
            return Protocol::Payload.new
          end

          raise ArgumentError.new("xAI transcription timestamps must be word")
        end

        def rejected_options(operation : String) : Array(String)
          operation == "transcribe" ? %w[format temperature prompt speaker_references named_speakers] : super
        end

        def transcription_url : String
          "stt"
        end

        def render_transcription_payload(file_part : Transport::Multipart::FilePart, *, model : String?,
                                         language : CrystalLLM::Transcription::Language?, format : String? = nil,
                                         speaker_names : Array(String)? = nil,
                                         speaker_references : Array(Attachment)? = nil,
                                         provider_options : Protocol::Payload = Protocol::Payload.new,
                                         prompt : String? = nil,
                                         temperature : Float64? = nil) : Protocol::Body
          form = Transport::Multipart::Form.new
          form["model"] = model ? MODEL_IDS.fetch(model, model) : nil
          form["language"] = CrystalLLM::Transcription.language_field(language) if language
          form["diarize"] = true if speaker_names
          provider_options.each do |name, value|
            form[name] = Transport::Multipart.from_json(value) unless name == "file"
          end
          form["file"] = file_part
          form
        end

        def parse_transcription_response(response : Transport::Response, *,
                                         model : String?) : CrystalLLM::Transcription
          data = response.body
          duration = Support::JSONValue.float?(Support::JSONValue.dig?(data, "duration"))

          CrystalLLM::Transcription.new(
            text: Support::JSONValue.string?(Support::JSONValue.dig?(data, "text")),
            model: model,
            language: Support::JSONValue.string?(Support::JSONValue.dig?(data, "language")),
            duration: duration,
            audio_seconds: duration,
            segments: Support::JSONValue.presence(Support::JSONValue.dig?(data, "channels")),
            words: Support::JSONValue.presence(Support::JSONValue.dig?(data, "words"))
          )
        end
      end
    end
  end
end
