# ported from lib/ruby_llm/protocols/gemini/file_transcription.rb @ ruby_llm 2.3.0
require "json"

module CrystalLLM
  module Protocols
    class Gemini < Protocol
      # Transcription by a dedicated transcription model, which takes one
      # audio file inline and neither streams nor names speakers.
      #
      # A protocol that includes it defines the three hooks the request goes
      # through:
      #
      #     def transcription_url(model : String?) : String
      #     def render_transcription_payload(attachment : Attachment, *, model : String?,
      #                                      language : CrystalLLM::Transcription::Language?,
      #                                      speaker_names : Array(String)?, provider_options : Payload,
      #                                      prompt : String?) : Payload
      #     def parse_transcription_response(response : Transport::Response, *,
      #                                      model : String?) : CrystalLLM::Transcription
      #
      # Divergences from ruby_llm:
      # - The first two are overloads beside the base seams of the same names,
      #   which take a multipart file part and no model: ruby_llm replaces the
      #   seams with other parameters, which a Crystal override cannot.
      #
      # :nodoc:
      module FileTranscription
        def rejected_options(operation : String) : Array(String)
          operation == "transcribe" ? ["named_speakers"] : super
        end

        def transcribe(audio_file : FileSource, *, model : String?, language : CrystalLLM::Transcription::Language?,
                       format : String? = nil,
                       speaker_names : Array(String)? = nil, speaker_references = nil,
                       provider_options : Payload = Payload.new, prompt : String? = nil,
                       temperature : Float64? = nil,
                       on_chunk : Proc(TranscriptionChunk, Nil)? = nil) : CrystalLLM::Transcription
          raise_transcription_streaming_unsupported if on_chunk
          validate_transcription_request(format: format, speaker_references: speaker_references,
            temperature: temperature)
          attachments = Attachment.wrap(audio_file, config: @config)
          unless attachments.size == 1 && attachments.first.audio?
            raise ArgumentError.new("Dedicated transcription requires exactly one audio file")
          end

          track_usage("transcription") do |tracker|
            payload = render_transcription_payload(attachments.first, model: model, language: language,
              speaker_names: speaker_names, provider_options: provider_options, prompt: prompt)
            response = @connection.post(transcription_url(model), payload, usage: tracker)
            parse_transcription_response(response, model: model)
          end
        end

        def validate_transcription_request(*, format : String?, speaker_references, temperature : Float64?) : Nil
          return unless format || speaker_references || temperature

          raise ArgumentError.new(
            "Dedicated transcription does not accept format, speaker references, or temperature")
        end
      end
    end
  end
end
