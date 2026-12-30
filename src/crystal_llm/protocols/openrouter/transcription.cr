# ported from lib/ruby_llm/protocols/openrouter/transcription.rb @ ruby_llm 2.3.0
require "json"

module CrystalLLM
  module Protocols
    module OpenRouter
      # :nodoc:
      module Transcription
        def transcribe(audio_file : Protocol::FileSource, *, model : String?,
                       language : CrystalLLM::Transcription::Language?,
                       format : String? = nil, speaker_names : Array(String)? = nil, speaker_references = nil,
                       provider_options : Protocol::Payload = Protocol::Payload.new, prompt : String? = nil,
                       temperature : Float64? = nil,
                       on_chunk : Proc(TranscriptionChunk, Nil)? = nil) : CrystalLLM::Transcription
          raise_transcription_streaming_unsupported if on_chunk
          validate_transcription_options(format: format, speaker_names: speaker_names,
            speaker_references: !speaker_references.nil?, prompt: prompt)
          track_usage("transcription") do |tracker|
            attachment = file_attachment(audio_file)
            payload = compact(json(
              model: model,
              input_audio: {data: attachment.encoded, format: attachment.format},
              language: language,
              temperature: temperature,
              response_format: format || (speaker_names ? "verbose_json" : "json")
            ))
            if speaker_names
              payload["provider"] = json_value(
                {options: {azure: {diarization: {enabled: true}}, deepgram: {diarize: true}}})
            end
            response = @connection.post(transcription_url, Support::Utils.deep_merge(payload, provider_options),
              usage: tracker)
            parse_transcription_response(response, model: model)
          end
        end

        private def validate_transcription_options(*, format : String?, speaker_names : Array(String)?,
                                                   speaker_references : Bool, prompt : String?) : Nil
          if speaker_references || (speaker_names && !speaker_names.empty?)
            raise ArgumentError.new(
              "OpenRouter accepts speaker_names: [] for diarization, but not speaker identities or reference audio")
          end
          if prompt
            raise ArgumentError.new(
              "OpenRouter transcription ignores prompt; use provider_options for backend hints")
          end
          validate_transcription_format(format, diarization: !speaker_names.nil?)
        end

        private def validate_transcription_format(format : String?, *, diarization : Bool) : Nil
          formats = diarization ? ["verbose_json"] : %w[json verbose_json]
          return if format.nil? || formats.includes?(format)

          raise ArgumentError.new(
            "OpenRouter transcription accepts json or verbose_json; diarization requires verbose_json")
        end
      end
    end
  end
end
