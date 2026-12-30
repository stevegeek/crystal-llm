# ported from lib/ruby_llm/protocols/chat_completions/transcription.rb @ ruby_llm 2.3.0
require "json"

module CrystalLLM
  module Protocols
    class ChatCompletions < Protocol
      # Audio transcription methods for the OpenAI API integration.
      module Transcription
        STREAM_TYPES = {
          "transcript.text.delta"   => CrystalLLM::TranscriptionChunk::DELTA,
          "transcript.text.partial" => CrystalLLM::TranscriptionChunk::PARTIAL,
          "transcript.text.segment" => CrystalLLM::TranscriptionChunk::SEGMENT,
          "transcript.text.done"    => CrystalLLM::TranscriptionChunk::DONE,
        }

        LANGUAGE_LIST_MODEL = /\Agpt-transcribe(-\d{4}-\d{2}-\d{2})?\z/

        def transcription_url : String
          "audio/transcriptions"
        end

        def render_transcription_options(*, timestamps : Timestamps, format : String? = nil,
                                         streaming : Bool = false) : Payload
          return Payload.new if timestamps.nil?

          values = case timestamps
                   in Array(String)  then timestamps
                   in Array(Symbol)  then timestamps.map(&.to_s)
                   in String, Symbol then [timestamps.to_s]
                   end
          unless !values.empty? && (values - %w[word segment]).empty?
            raise ArgumentError.new("Transcription timestamps must be word or segment")
          end
          if streaming || (format && format != "verbose_json")
            raise ArgumentError.new("Transcription timestamps require a non-streaming verbose_json response")
          end

          json(response_format: "verbose_json", timestamp_granularities: values)
        end

        def render_transcription_payload(file_part : Transport::Multipart::FilePart, *, model : String?,
                                         language : CrystalLLM::Transcription::Language?, format : String? = nil,
                                         speaker_names : Array(String)? = nil,
                                         speaker_references : Array(Attachment)? = nil,
                                         provider_options : Payload = Payload.new, prompt : String? = nil,
                                         temperature : Float64? = nil) : Body
          upload_form(
            provider_options,
            **{model: model, file: file_part},
            **render_transcription_language(language, model: model),
            response_format: format || default_response_format(model),
            prompt: prompt,
            temperature: temperature,
            known_speaker_names: speaker_names,
            known_speaker_references: encode_speaker_references(speaker_references)
          )
        end

        # gpt-transcribe takes a list of languages, the other models one.
        private def render_transcription_language(language : CrystalLLM::Transcription::Language?, *,
                                                  model : String?) : NamedTuple(
          language: CrystalLLM::Transcription::Language?, languages: Array(String)?)
          return {language: language, languages: nil} unless model.to_s.matches?(LANGUAGE_LIST_MODEL)

          {language: nil, languages: CrystalLLM::Transcription.languages(language)}
        end

        # OpenAI streams transcriptions as server-sent events carrying text
        # deltas, completed segments on diarization models, and a final
        # event with the whole transcript and its usage.
        def stream_transcription(payload : Body, *, model : String?,
                                 &block : TranscriptionChunk ->) : CrystalLLM::Transcription
          chunks = [] of TranscriptionChunk
          request = payload.dup
          case request
          in Payload                    then request["stream"] = JSON::Any.new("true")
          in Transport::Multipart::Form then request["stream"] = "true"
          end

          response = stream_events(transcription_url, request) do |data|
            chunk = build_transcription_chunk(data)
            @stream_finished ||= chunk.done?
            chunks << chunk
            block.call chunk
          end
          require_finished_stream(response, !chunks.empty?) if @provider.transcription_done_event_required?

          build_streamed_transcription(chunks, model: model)
        end

        def parse_transcription_response(response : Transport::Response, *,
                                         model : String?) : CrystalLLM::Transcription
          data = response.body

          if text = data.as_s?
            return CrystalLLM::Transcription.new(text: text, model: model)
          end

          fields = data.as_h? || {} of String => JSON::Any
          usage = fields["usage"]?.try(&.as_h?) || {} of String => JSON::Any
          duration = Support::JSONValue.float?(fields["duration"]?)

          CrystalLLM::Transcription.new(
            **transcription_tokens(usage),
            text: Support::JSONValue.string?(fields["text"]?),
            model: model,
            language: Support::JSONValue.string?(fields["language"]?),
            duration: duration || transcription_duration(usage),
            segments: Support::JSONValue.presence(fields["segments"]?),
            words: Support::JSONValue.presence(fields["words"]?),
            audio_seconds: billed_audio_seconds(usage, duration),
            reported_cost: reported_cost(usage)
          )
        end

        private def encode_speaker_references(references : Array(Attachment)?) : Array(String)?
          references.try(&.map(&.for_llm))
        end

        private def reported_cost(usage : Hash(String, JSON::Any)) : Float64?
          nil
        end

        # Diarization models return plain text with no segments unless the
        # response format asks for them.
        private def default_response_format(model : String?) : String?
          "diarized_json" if model.to_s.includes?("diarize")
        end

        private def build_transcription_chunk(data : Hash(String, JSON::Any)) : TranscriptionChunk
          type = data["type"]?.try(&.as_s?).try { |name| STREAM_TYPES[name]? }

          TranscriptionChunk.new(
            type: type,
            delta: Support::JSONValue.string?(data["delta"]?),
            text: type == TranscriptionChunk::DONE ? Support::JSONValue.string?(data["text"]?) : nil,
            segment: type == TranscriptionChunk::SEGMENT ? data.reject("type") : nil,
            raw: data
          )
        end

        private def build_streamed_transcription(chunks : Array(TranscriptionChunk), *,
                                                 model : String?) : CrystalLLM::Transcription
          final = chunks.reverse.find(&.done?)
          data = final.try(&.raw).try(&.as_h?) || {} of String => JSON::Any
          usage = data["usage"]?.try(&.as_h?) || {} of String => JSON::Any

          CrystalLLM::Transcription.new(
            **transcription_tokens(usage),
            text: final.try(&.text) || streamed_transcript_text(chunks),
            model: model,
            language: Support::JSONValue.string?(data["language"]?),
            duration: transcription_duration(usage),
            segments: streamed_transcription_segments(chunks, data),
            audio_seconds: billed_audio_seconds(usage),
            reported_cost: reported_cost(usage)
          )
        end

        # Diarization models stream segments instead of deltas, so the
        # transcript is rebuilt from whichever the provider sent.
        private def streamed_transcript_text(chunks : Array(TranscriptionChunk)) : String
          deltas = chunks.compact_map(&.delta)
          return deltas.join unless deltas.empty?

          chunks.compact_map { |chunk| chunk.segment.try { |segment| Support::JSONValue.string?(segment["text"]) } }
            .join(" ")
        end

        private def streamed_transcription_segments(
          chunks : Array(TranscriptionChunk), data : Hash(String, JSON::Any),
        ) : Array(CrystalLLM::Transcription::Segment)?
          segments = if listed = truthy_value(data["segments"]?)
                       CrystalLLM::Transcription::Segment.wrap(listed) || [] of CrystalLLM::Transcription::Segment
                     else
                       chunks.compact_map(&.segment)
                     end
          segments.empty? ? nil : segments
        end

        private def transcription_tokens(usage : Hash(String, JSON::Any))
          {
            input_tokens:  Support::JSONValue.integer?(truthy_value(usage["input_tokens"]?) || usage["prompt_tokens"]?),
            output_tokens: Support::JSONValue.integer?(
              truthy_value(usage["output_tokens"]?) || usage["completion_tokens"]?),
          }
        end

        private def transcription_duration(usage : Hash(String, JSON::Any)) : Float64?
          Support::JSONValue.float?(usage["seconds"]?)
        end

        private def billed_audio_seconds(usage : Hash(String, JSON::Any), duration : Float64? = nil) : Float64?
          return Support::JSONValue.float?(usage["seconds"]?) if usage["type"]?.try(&.as_s?) == "duration"

          duration if transcription_tokens(usage).values.all?(Nil)
        end
      end
    end
  end
end
