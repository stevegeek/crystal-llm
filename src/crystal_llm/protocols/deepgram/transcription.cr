# ported from lib/ruby_llm/protocols/deepgram/transcription.rb @ ruby_llm 2.3.0
require "json"
require "uri"

module CrystalLLM
  module Protocols
    class Deepgram < Protocol
      # Transcription dialect for the Deepgram speech-to-text API. Every
      # option is a query parameter on v1/listen, and the body is either the
      # audio bytes or a JSON pointer to a remote url. Requesting speaker
      # labels turns on diarization, which labels each word and utterance
      # with a numeric speaker index.
      #
      # Divergence from ruby_llm: the audio bytes travel as a String holding
      # them, and audio that cannot be read is sent as an empty body.
      module Transcription
        # Turned on by default so the transcript reads like the transcripts
        # every other provider returns. Smart formatting punctuates and
        # formats numbers, dates, and currency; utterances split the
        # transcript into timed segments.
        DEFAULT_PARAMS = {"smart_format" => JSON::Any.new(true), "utterances" => JSON::Any.new(true)}

        # The batch diarizer to run. "latest" tracks Deepgram's current
        # generally available diarizer, which the boolean diarize parameter
        # it deprecates does not.
        DIARIZE_MODEL = "latest"

        def render_transcription_options(*, timestamps : Timestamps, format : String? = nil,
                                         streaming : Bool = false) : Payload
          return Payload.new if timestamps.nil? || timestamps == "word" || timestamps == :word

          raise ArgumentError.new("Deepgram transcription timestamps must be word")
        end

        def rejected_options(operation : String) : Array(String)
          operation == "transcribe" ? %w[format temperature speaker_references named_speakers] : super
        end

        def transcribe(audio_file : FileSource, *, model : String?, language : CrystalLLM::Transcription::Language?,
                       format : String? = nil,
                       speaker_names : Array(String)? = nil, speaker_references = nil,
                       provider_options : Payload = Payload.new, prompt : String? = nil,
                       temperature : Float64? = nil,
                       on_chunk : Proc(TranscriptionChunk, Nil)? = nil) : CrystalLLM::Transcription
          if on_chunk
            return stream_live_transcription(audio_file, model: model, language: language,
              speaker_names: speaker_names, provider_options: provider_options, prompt: prompt) do |chunk|
              on_chunk.call(chunk)
            end
          end

          track_usage("transcription") do |tracker|
            attachment = file_attachment(audio_file)
            url = transcription_url(model: model, language: language, speaker_names: speaker_names,
              provider_options: provider_options, prompt: prompt)
            payload = render_transcription_payload(attachment)
            response = post_transcription(url, payload, attachment, tracker)
            parse_transcription_response(response, model: model, language: language)
          end
        end

        def transcription_url(*, model : String?, language : CrystalLLM::Transcription::Language? = nil,
                              speaker_names : Array(String)? = nil,
                              provider_options : Payload = Payload.new, prompt : String? = nil) : String
          params = transcription_params(model: model, language: language, speaker_names: speaker_names,
            provider_options: provider_options, prompt: prompt)
          "v1/listen?#{encode_query(params)}"
        end

        def transcription_params(*, model : String?, language : CrystalLLM::Transcription::Language? = nil,
                                 speaker_names : Array(String)? = nil, provider_options : Payload = Payload.new,
                                 prompt : String? = nil) : Payload
          params = json(model: model, language: language).merge(DEFAULT_PARAMS)
          compact(params.merge(transcription_hint_params(speaker_names: speaker_names, prompt: prompt))
            .merge(provider_options))
        end

        # Deepgram fetches remote audio itself, so a url attachment is sent
        # as a JSON pointer and everything else is uploaded as raw bytes.
        def render_transcription_payload(attachment : Attachment) : Payload | String | Nil
          return json(url: attachment.source.to_s) if attachment.url?

          attachment.content
        end

        def parse_transcription_response(response : Transport::Response, *, model : String?,
                                         language : CrystalLLM::Transcription::Language? = nil) : CrystalLLM::Transcription
          data = response.body
          channel = Support::JSONValue.dig?(data, "results", "channels", 0)
          alternative = Support::JSONValue.dig?(channel, "alternatives", 0)

          duration = Support::JSONValue.float?(Support::JSONValue.dig?(data, "metadata", "duration"))

          CrystalLLM::Transcription.new(
            text: Support::JSONValue.string?(Support::JSONValue.dig?(alternative, "transcript")),
            model: model,
            language: Support::JSONValue.string?(
              Support::JSONValue.presence(Support::JSONValue.dig?(channel, "detected_language"))) ||
                      CrystalLLM::Transcription.known_language(language),
            duration: duration,
            audio_seconds: duration,
            segments: Support::JSONValue.presence(Support::JSONValue.dig?(data, "results", "utterances")),
            words: Support::JSONValue.presence(Support::JSONValue.dig?(alternative, "words"))
          )
        end

        private def transcription_hint_params(*, speaker_names : Array(String)?, prompt : String?) : Payload
          params = Payload.new
          params["diarize_model"] = JSON::Any.new(DIARIZE_MODEL) if speaker_names
          params["keyterm"] = json_value([prompt]) if prompt
          params
        end

        private def post_transcription(url : String, payload : Payload | String | Nil, attachment : Attachment,
                                       tracker : Accounting::Usage::Tracker?) : Transport::Response
          @connection.post(url, payload || "", usage: tracker) do |request|
            request.headers["Content-Type"] = attachment.mime_type unless attachment.url?
          end
        end
      end
    end
  end
end
