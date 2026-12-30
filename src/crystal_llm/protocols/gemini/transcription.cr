# ported from lib/ruby_llm/protocols/gemini/transcription.rb @ ruby_llm 2.3.0
require "json"

module CrystalLLM
  module Protocols
    class Gemini < Protocol
      # Audio transcription helpers for the Gemini API implementation.
      #
      # Divergences from ruby_llm:
      # - `render_transcription_payload` and `transcription_url` take what
      #   ruby_llm's private methods of those names take (the Attachment, the
      #   model id), beside the seams `Protocol` declares, which this
      #   protocol does not use.
      # - `parse_transcription_response` is public, as the seam `Protocol`
      #   declares (ruby_llm: private).
      module Transcription
        DEFAULT_PROMPT = "Transcribe the provided audio and respond with only the transcript text."

        # What `parse_usage` returns, ready to splat into
        # `CrystalLLM::Transcription.new`.
        alias Usage = NamedTuple(input_tokens: Int64?, output_tokens: Int64?, cache_read_tokens: Int64?)

        def rejected_options(operation : String) : Array(String)
          operation == "transcribe" ? %w[speaker_names speaker_references] : super
        end

        def transcribe(audio_file : FileSource, *, model : String?, language : CrystalLLM::Transcription::Language?,
                       format : String? = nil,
                       speaker_names : Array(String)? = nil, speaker_references = nil,
                       provider_options : Payload = Payload.new, prompt : String? = nil,
                       temperature : Float64? = nil,
                       on_chunk : Proc(TranscriptionChunk, Nil)? = nil) : CrystalLLM::Transcription
          raise_transcription_streaming_unsupported if on_chunk

          track_usage("transcription") do |tracker|
            attachment = audio_file.is_a?(Attachment) ? audio_file : Attachment.new(audio_file, config: @config)
            payload = render_transcription_payload(attachment, language: language, format: format,
              provider_options: provider_options, prompt: prompt, temperature: temperature)
            response = @connection.post(transcription_url(model), payload, usage: tracker)
            parse_transcription_response(response, model: model)
          end
        end

        def parse_transcription_response(response : Transport::Response, *,
                                         model : String?) : CrystalLLM::Transcription
          data = response.body
          text = parse_text(data)
          raise_if_transcription_blocked(data, text, response)
          usage = parse_usage(data)

          CrystalLLM::Transcription.new(
            **usage,
            text: text,
            model: model
          )
        end

        private def transcription_url(model : String?) : String
          "models/#{model}:generateContent"
        end

        private def render_transcription_payload(attachment : Attachment, *,
                                                 language : CrystalLLM::Transcription::Language?,
                                                 format : String? = nil, provider_options : Payload = Payload.new,
                                                 prompt : String? = nil, temperature : Float64? = nil) : Payload
          prompt = build_prompt(prompt, language)
          audio_part = render_audio_part(attachment)
          raise UnsupportedAttachmentError.new(attachment.mime_type) unless attachment.audio?

          payload = json(
            contents: [{role: "user", parts: [{text: prompt}, audio_part]}],
            generationConfig: build_generation_config(format: format, temperature: temperature)
          )

          Support::Utils.deep_merge(payload, provider_options)
        end

        private def build_generation_config(*, format : String?, temperature : Float64?) : Hash(String, JSON::Any)
          config = json(responseMimeType: format || "text/plain")
          config["temperature"] = JSON::Any.new(temperature) if temperature
          config
        end

        private def build_prompt(custom_prompt : String?, language : CrystalLLM::Transcription::Language?) : String
          prompt = DEFAULT_PROMPT
          prompt += " Respond in the #{language} language." if language
          prompt += " #{custom_prompt}" if custom_prompt
          prompt
        end

        private def render_audio_part(attachment : Attachment) : Hash(String, JSON::Any)
          json(inline_data: {mime_type: attachment.mime_type, data: attachment.encoded})
        end

        # Gemini returns no candidates only for a prompt it blocked.
        private def raise_if_transcription_blocked(data : JSON::Any, text : String?,
                                                   response : Transport::Response) : Nil
          return unless text.to_s.empty? && data.as_h?

          reason = Support::JSONValue.string?(
            truthy_value(dig(data, "candidates", 0, "finishReason")) ||
            truthy_value(dig(data, "promptFeedback", "blockReason")))
          return unless dig(data, "candidates", 0).nil? ||
                        normalize_finish_reason(reason) == "content_filter"

          usage = parse_usage(data)
          @usage_tracker.try(&.observe_tokens(Tokens.new(input: usage[:input_tokens], output: usage[:output_tokens],
            cache_read: usage[:cache_read_tokens])))
          raise ContentFilterError.new(["Gemini blocked the transcription", reason].compact.join(": "),
            response: response)
        end

        private def parse_text(data : JSON::Any) : String?
          candidate = truthy_value(dig(data, "candidates", 0))
          return unless candidate

          parts = json_list(dig(candidate, "content", "parts"))
          texts = parts.reject { |part| truthy_value(dig(part, "thought")) }
            .compact_map { |part| Support::JSONValue.string?(truthy_value(dig(part, "text"))) }
          texts.join unless texts.empty?
        end

        private def parse_usage(data : JSON::Any) : Usage
          metadata = truthy_value(dig(data, "usageMetadata"))
          return {input_tokens: nil, output_tokens: nil, cache_read_tokens: nil} unless metadata

          {
            input_tokens:      input_tokens(data),
            output_tokens:     sum_output_tokens(metadata),
            cache_read_tokens: Support::JSONValue.integer?(dig(metadata, "cachedContentTokenCount")),
          }
        end

        private def sum_output_tokens(metadata : JSON::Any) : Int64
          candidates = Support::JSONValue.integer?(dig(metadata, "candidatesTokenCount")) || 0_i64
          thoughts = Support::JSONValue.integer?(dig(metadata, "thoughtsTokenCount")) || 0_i64
          candidates + thoughts
        end
      end
    end
  end
end
