# ported from lib/ruby_llm/providers/bedrock/mantle/voxtral.rb @ ruby_llm 2.3.0
require "json"
require "./chat_completions"

module CrystalLLM
  module Providers
    class Bedrock < Provider
      module Mantle
        # Voxtral transcription through Mantle's audio-capable Chat
        # Completions API.
        #
        # Divergence: the payload is rendered by `render_voxtral_payload`,
        # which ruby_llm names `render_transcription_payload`; that name is
        # the base seam that renders a multipart upload.
        class Voxtral < ChatCompletions
          def transcribe(audio_file : FileSource, *, model : String?, language : CrystalLLM::Transcription::Language?,
                         format : String? = nil,
                         speaker_names : Array(String)? = nil, speaker_references = nil,
                         provider_options : Payload = Payload.new, prompt : String? = nil,
                         temperature : Float64? = nil,
                         on_chunk : Proc(CrystalLLM::TranscriptionChunk, Nil)? = nil) : CrystalLLM::Transcription
            validate_transcription_options(format: format, speaker_names: speaker_names,
              speaker_references: speaker_references)

            track_usage("transcription") do
              payload = render_voxtral_payload(audio_file, model: model, language: language, prompt: prompt,
                temperature: temperature, provider_options: provider_options)
              if on_chunk
                stream_transcription(payload, model: model) { |chunk| on_chunk.call(chunk) }
              else
                url = completion_url
                parse_transcription_response(signed_post(url, payload), model: model)
              end
            end
          end

          def render_transcription_options(*, timestamps : Timestamps, format : String? = nil,
                                           streaming : Bool = false) : Payload
            return Payload.new if timestamps.nil?

            raise ArgumentError.new("Bedrock Voxtral does not return timestamps")
          end

          def stream_transcription(payload : Body, *, model : String?,
                                   &block : CrystalLLM::TranscriptionChunk ->) : CrystalLLM::Transcription
            fields = payload.is_a?(Payload) ? payload : raise ArgumentError.new("Bedrock Voxtral streams a JSON payload")
            payload = Support::Utils.deep_merge(fields, json(stream: true, stream_options: {include_usage: true}))
            tracker = @usage_tracker
            message = stream_response(payload) do |chunk|
              tracker.try(&.observe(chunk)) if chunk.tokens.input || chunk.tokens.output
              next if chunk.content.to_s.empty?

              block.call(CrystalLLM::TranscriptionChunk.new(type: CrystalLLM::TranscriptionChunk::DELTA, delta: chunk.content))
            end
            raise_incomplete_transcript(message.raw.as?(Transport::Response)) unless message.finish_reason == "stop"

            result = CrystalLLM::Transcription.new(text: message.content.to_s, model: message.model || model)
            block.call(CrystalLLM::TranscriptionChunk.new(type: CrystalLLM::TranscriptionChunk::DONE, text: result.text))
            tokens = message.tokens
            tokens = Tokens.new if tokens.input.nil? && tokens.output.nil?
            @usage_tracker.try(&.succeed_attempts(tokens: [tokens.as(Tokens?)]))
            result
          end

          def parse_transcription_response(response : Transport::Response, *,
                                           model : String?) : CrystalLLM::Transcription
            data = response.body
            text = Support::JSONValue.dig?(data, "choices", 0, "message", "content").try(&.as_s?)
            raise Error.new("Bedrock returned no transcript", response: response) unless text

            usage = Support::JSONValue.dig?(data, "usage").try(&.as_h?) || {} of String => JSON::Any
            result = CrystalLLM::Transcription.new(**transcription_tokens(usage), text: text,
              model: Support::JSONValue.string?(Support::JSONValue.dig?(data, "model")) || model)
            finish_reason = Support::JSONValue.dig?(data, "choices", 0, "finish_reason")
            return result if finish_reason.nil? || finish_reason.raw.nil? || finish_reason.as_s? == "stop"

            @usage_tracker.try(&.observe_tokens(result.tokens))
            raise_incomplete_transcript(response)
          end

          private def raise_incomplete_transcript(response : Transport::Response?) : NoReturn
            raise Error.new("Bedrock Voxtral did not complete the transcript", response: response)
          end

          private def validate_transcription_options(*, format : String?, speaker_names : Array(String)?,
                                                     speaker_references) : Nil
            unless format.nil? || %w[text text/plain].includes?(format)
              raise ArgumentError.new("Bedrock Voxtral returns plain text transcripts")
            end
            return unless speaker_names || speaker_references

            raise ArgumentError.new("Bedrock Voxtral does not return speaker labels or timestamps")
          end

          private def render_voxtral_payload(audio_file : FileSource, *, model : String?,
                                             language : CrystalLLM::Transcription::Language?,
                                             prompt : String?, temperature : Float64?,
                                             provider_options : Payload) : Payload
            attachments = Attachment.wrap(audio_file, config: @config)
            raise ArgumentError.new("Transcription requires exactly one audio file") unless attachments.size == 1

            attachment = attachments.first
            raise UnsupportedAttachmentError.new(attachment.mime_type) unless attachment.audio?

            content = [
              JSON::Any.new(Protocols::ChatCompletions::Media.render_audio(attachment)),
              json_value({type: "text", text: transcription_prompt(prompt, language)}),
            ]
            payload = json(model: model, messages: [{role: "user", content: content}])
            payload["temperature"] = temperature ? JSON::Any.new(temperature) : JSON::Any.new(0_i64)
            Support::Utils.deep_merge(payload, provider_options)
          end

          private def transcription_prompt(prompt : String?, language : CrystalLLM::Transcription::Language?) : String
            [
              "Transcribe the audio verbatim. Return only the transcript text.",
              ("The audio language is #{language}." if language),
              prompt,
            ].compact.join(" ")
          end
        end
      end
    end
  end
end
