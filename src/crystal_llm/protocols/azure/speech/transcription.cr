# ported from lib/ruby_llm/protocols/azure/speech/transcription.rb @ ruby_llm 2.3.0
require "json"

module CrystalLLM
  module Protocols
    module Azure
      class Speech < Protocol
        # Fast transcription on Azure AI Speech. The request is multipart:
        # the audio, and a JSON definition carrying the options. A prompt
        # becomes a phrase list, and asking for speakers turns on
        # diarization.
        #
        # Several languages are candidates for Azure to identify the spoken
        # one from.
        #
        # Divergence from ruby_llm: `prompt:` is one phrase, as on every
        # protocol. Several go in
        # `provider_options: {phraseList: {phrases: [...]}}`.
        module Transcription
          # Azure masks profanity unless told otherwise. Turned off so the
          # transcript reads like the transcripts every other provider
          # returns; pass `provider_options: {profanityFilterMode: "Masked"}`
          # to mask it.
          DEFAULT_DEFINITION = {"profanityFilterMode" => JSON::Any.new("None")}

          def render_transcription_options(*, timestamps : Timestamps, format : String? = nil,
                                           streaming : Bool = false) : Payload
            return Payload.new if timestamps.nil?
            return Payload.new if (timestamps.is_a?(String) || timestamps.is_a?(Symbol)) && timestamps.to_s == "word"

            raise ArgumentError.new("Azure Speech transcription timestamps must be word")
          end

          def rejected_options(operation : String) : Array(String)
            operation == "transcribe" ? %w[format temperature speaker_references named_speakers] : super
          end

          def transcription_url : String
            @provider.as(Providers::Azure).azure_speech_transcription_url
          end

          def render_transcription_payload(file_part : Transport::Multipart::FilePart, *, model : String?,
                                           language : CrystalLLM::Transcription::Language?, format : String? = nil,
                                           speaker_names : Array(String)? = nil,
                                           speaker_references : Array(Attachment)? = nil,
                                           provider_options : Payload = Payload.new, prompt : String? = nil,
                                           temperature : Float64? = nil) : Body
            form = Transport::Multipart::Form.new
            form["audio"] = file_part
            form["definition"] = render_transcription_definition(language: language, speaker_names: speaker_names,
              prompt: prompt, provider_options: provider_options).to_json
            form
          end

          def render_transcription_definition(*, language : CrystalLLM::Transcription::Language? = nil,
                                              speaker_names : Array(String)? = nil,
                                              prompt : String? = nil,
                                              provider_options : Payload = Payload.new) : Payload
            definition = DEFAULT_DEFINITION.dup
            definition["locales"] = json_value(CrystalLLM::Transcription.languages(language)) if language
            definition["diarization"] = json_value({enabled: true}) if speaker_names
            definition["phraseList"] = json_value({phrases: [prompt]}) if prompt
            Support::Utils.deep_merge(definition, provider_options)
          end

          def transcribe(audio_file : FileSource, *, model : String?, language : CrystalLLM::Transcription::Language?,
                         format : String? = nil,
                         speaker_names : Array(String)? = nil, speaker_references = nil,
                         provider_options : Payload = Payload.new, prompt : String? = nil,
                         temperature : Float64? = nil,
                         on_chunk : Proc(TranscriptionChunk, Nil)? = nil) : CrystalLLM::Transcription
            raise_transcription_streaming_unsupported if on_chunk

            unsupported_operation("transcribe") do
              track_usage("transcription") do |_tracker|
                file_part = build_audio_file_part(audio_file)
                payload = render_transcription_payload(file_part, model: model, language: language,
                  speaker_names: speaker_names, prompt: prompt, provider_options: provider_options)
                parse_transcription_response(post_transcription(payload), model: model)
              rescue error : CrystalLLM::Error
                raise error unless no_language_identified?(error.response)

                CrystalLLM::Transcription.new(text: "", model: model)
              end
            end
          end

          def parse_transcription_response(response : Transport::Response, *,
                                           model : String?) : CrystalLLM::Transcription
            data = response.body
            phrases = speech_list(Support::JSONValue.dig?(data, "phrases"))
            duration = Support::JSONValue.float?(Support::JSONValue.dig?(data, "durationMilliseconds")).try(&./(1000.0))
            texts = speech_list(Support::JSONValue.dig?(data, "combinedPhrases")).map do |phrase|
              Support::JSONValue.string?(Support::JSONValue.dig?(phrase, "text"))
            end

            CrystalLLM::Transcription.new(
              text: texts.join("\n"),
              model: model,
              language: phrases.compact_map { |phrase| Support::JSONValue.dig?(phrase, "locale").try(&.as_s?) }.first?,
              duration: duration,
              audio_seconds: billed_seconds(response) || duration,
              segments: phrases.map { |phrase| timed(speech_fields(phrase).reject("words")) },
              words: words_in(phrases)
            )
          end

          private def post_transcription(payload : Body) : Transport::Response
            url = transcription_url
            headers = @provider.as(Providers::Azure).azure_speech_headers
            @connection.post(url, payload, usage: @usage_tracker) do |request|
              headers.each { |name, value| request.headers[name] = value }
            end
          end

          # Given candidate languages, Azure answers silence with a 422 that
          # bills nothing, where every other provider returns an empty
          # transcript.
          private def no_language_identified?(response : Transport::Response?) : Bool
            return false unless response && response.status == 422

            body = response.body
            if text = body.as_s?
              body = JSON.parse(text)
            end
            Support::JSONValue.dig?(body, "innerError", "code").try(&.as_s?) == "NoLanguageIdentified"
          rescue JSON::ParseException
            false
          end

          # Azure bills whole seconds and reports them in a header, as
          # `CognitiveServices.SpeechServices.BatchSpeechtoTextSync=4`.
          private def billed_seconds(response : Transport::Response) : Float64?
            response.headers["csp-billing-usage"]?.to_s.scan(/=(\d+(?:\.\d+)?)/).max_of?(&.[1].to_f64)
          end

          private def words_in(phrases : Array(JSON::Any)) : Array(Payload)
            phrases.flat_map do |phrase|
              fields = speech_fields(phrase)
              speech_list(fields["words"]?).map { |word| timed(speech_fields(word).merge(fields.select("speaker"))) }
            end
          end

          private def timed(part : Payload) : Payload
            offset = Support::JSONValue.float?(part["offsetMilliseconds"]?)
            return part unless offset

            duration = (Support::JSONValue.integer?(part["durationMilliseconds"]?) || 0_i64).to_f64
            part.merge(json(start: offset / 1000.0, end: (offset + duration) / 1000.0))
          end

          private def speech_fields(value : JSON::Any) : Payload
            value.as_h? || Payload.new
          end

          # Ruby's `Array(value)` over wire data.
          private def speech_list(value : JSON::Any?) : Array(JSON::Any)
            return [] of JSON::Any if value.nil? || value.raw.nil?

            value.as_a? || [value]
          end
        end
      end
    end
  end
end
