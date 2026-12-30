# ported from lib/ruby_llm/protocols/meta/transcription.rb @ ruby_llm 2.3.0
require "json"
require "./transcription/stream"

module CrystalLLM
  module Protocols
    module Meta
      # Muse Voice Transcribe on /v1/asr/transcribe. The settings travel as a
      # JSON multipart part beside the WAV audio. The mode decides what comes
      # back: one transcript by default, timed turns with ENDPOINTING, and
      # turns labelled with a speaker with DIARIZATION. Accepting an event
      # stream returns the same events as Meta's realtime endpoint.
      # https://dev.meta.ai/docs/speech-to-text
      module Transcription
        STREAM_HEADERS = {"Accept" => "text/event-stream"}

        def rejected_options(operation : String) : Array(String)
          operation == "transcribe" ? %w[format temperature speaker_references named_speakers] : super
        end

        def render_transcription_options(*, timestamps : Protocol::Timestamps, format : String? = nil,
                                         streaming : Bool = false) : Protocol::Payload
          options = streaming ? json(emitAudioProgress: false) : Protocol::Payload.new
          return options if timestamps.nil?

          values = timestamps.is_a?(Array) ? timestamps.map(&.to_s) : [timestamps.to_s]
          raise ArgumentError.new("Meta transcription timestamps must be segment") unless values == ["segment"]

          options.merge({"mode" => JSON::Any.new("ENDPOINTING")})
        end

        def transcription_url : String
          "asr/transcribe"
        end

        def render_transcription_payload(file_part : Transport::Multipart::FilePart, *, model : String?,
                                         language : CrystalLLM::Transcription::Language?, format : String? = nil,
                                         speaker_names : Array(String)? = nil,
                                         speaker_references : Array(Attachment)? = nil,
                                         provider_options : Protocol::Payload = Protocol::Payload.new,
                                         prompt : String? = nil, temperature : Float64? = nil) : Protocol::Body
          settings = compact(json(model: model, audioEncoding: "WAV",
            languageBias: CrystalLLM::Transcription.languages(language),
            keywords: prompt.try { |value| [value] }))
          settings = settings.merge(provider_options)
          settings["mode"] = JSON::Any.new("DIARIZATION") if speaker_names

          form = Transport::Multipart::Form.new
          form["request"] = Transport::Multipart::ParamPart.new(settings.to_json, "application/json")
          form["audio"] = render_transcription_audio(file_part)
          form
        end

        def parse_transcription_response(response : Transport::Response, *,
                                         model : String?) : CrystalLLM::Transcription
          data = response.body
          duration = Support::JSONValue.float?(data["audioDurationMs"]?).try { |milliseconds| milliseconds / 1000.0 }
          turns = data["turns"]?.try(&.as_a?) || [] of JSON::Any

          CrystalLLM::Transcription.new(
            text: Support::JSONValue.string?(data["transcript"]?), model: model, duration: duration,
            audio_seconds: duration,
            segments: turns.empty? ? nil : turns.map { |turn| parse_transcription_turn(turn.as_h) }
          )
        end

        def stream_transcription(payload : Protocol::Body, *, model : String?,
                                 &block : TranscriptionChunk ->) : CrystalLLM::Transcription
          stream = Protocols::Meta::Transcription::Stream.new(model: model, provider: @provider.slug, config: @config) { |chunk| block.call(chunk) }
          url = transcription_url
          stream_events(url, payload, STREAM_HEADERS) { |event| stream.process(event) }
          stream.finish
        end

        # Meta answers "Malformed multipart body" to a part with its own
        # Content-Length, which a file part always carries.
        private def render_transcription_audio(file_part : Transport::Multipart::FilePart) : Transport::Multipart::ParamPart
          audio = String.new(file_part.read)
          file_part.io.close
          Transport::Multipart::ParamPart.new(audio, file_part.content_type)
        end

        private def parse_transcription_turn(turn : Hash(String, JSON::Any)) : Hash(String, JSON::Any)
          turn.merge({
            "text"  => turn["transcript"]? || JSON::Any.new(nil),
            "start" => JSON::Any.new(Support::JSONValue.float?(turn["startMs"]?).not_nil! / 1000.0),
            "end"   => JSON::Any.new(Support::JSONValue.float?(turn["endMs"]?).not_nil! / 1000.0),
          })
        end
      end
    end
  end
end
