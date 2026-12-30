# ported from lib/ruby_llm/protocols/interactions/transcription.rb @ ruby_llm 2.3.0
require "json"
require "../gemini/file_transcription"

module CrystalLLM
  module Protocols
    class Interactions < Protocol
      # Dedicated transcription through the Gemini Interactions API.
      #
      # Divergences from ruby_llm:
      # - The audio goes inline as an Attachment, not as the multipart file
      #   part the base seams take, so `render_transcription_payload` and
      #   `transcription_url` here are overloads beside those seams. See
      #   `Gemini::FileTranscription`.
      #
      # :nodoc:
      module Transcription
        include Gemini::FileTranscription

        def render_transcription_options(*, timestamps : Timestamps, format : String? = nil,
                                         streaming : Bool = false) : Payload
          return Payload.new if timestamps.nil?
          unless (timestamps.is_a?(String) || timestamps.is_a?(Symbol)) && timestamps.to_s == "word"
            raise ArgumentError.new("Gemini transcription timestamps must be word")
          end

          json(generation_config: {transcription_config: {mode: {type: "verbatim",
                                                                 timestamp_granularities: ["word"]}}})
        end

        def transcription_url(model : String?) : String
          completion_url
        end

        def render_transcription_payload(attachment : Attachment, *, model : String?,
                                         language : CrystalLLM::Transcription::Language?,
                                         speaker_names : Array(String)?, provider_options : Payload,
                                         prompt : String?) : Payload
          config = compact(json(language_codes: CrystalLLM::Transcription.languages(language),
            custom_vocabulary: prompt.try { |word| [word] }))
          config["mode"] = json_value({type: "verbatim", diarization_mode: "speaker"}) if speaker_names
          payload = json(model: model, store: false,
            input: [{type: "audio", mime_type: attachment.mime_type, data: attachment.encoded}],
            generation_config: {transcription_config: config})
          Support::Utils.deep_merge(payload, provider_options)
        end

        def parse_transcription_response(response : Transport::Response, *,
                                         model : String?) : CrystalLLM::Transcription
          data = response.body
          message = parse_completion_body(data, raw: response).not_nil!
          steps = data.as_h?.try(&.["steps"]?).try(&.as_a?) || [] of JSON::Any
          notes = steps.flat_map { |step| interaction_field(step, "content").try(&.as_a?) || [] of JSON::Any }
            .flat_map { |part| interaction_field(part, "annotations").try(&.as_a?) || [] of JSON::Any }
          words = notes.compact_map do |item|
            parse_transcription_word(item) if interaction_step_type(item) == "word_info"
          end
          usage = parse_interaction_usage(data.as_h?.try(&.["usage"]?))
          CrystalLLM::Transcription.new(text: message.content, model: model, words: words.empty? ? nil : words,
            input_tokens: usage[:input_tokens], output_tokens: usage[:output_tokens])
        end

        def parse_transcription_word(word : JSON::Any) : Hash(String, JSON::Any)
          compact({
            "word"    => interaction_field(word, "text") || JSON::Any.new(nil),
            "speaker" => interaction_field(word, "speaker") || JSON::Any.new(nil),
            "start"   => JSON::Any.new(transcription_offset(interaction_field(word, "start_offset"))),
            "end"     => JSON::Any.new(transcription_offset(interaction_field(word, "end_offset"))),
          })
        end

        # The seconds of an offset such as "1.250s".
        private def transcription_offset(offset : JSON::Any?) : Float64?
          return unless offset

          offset.as_s.rchop("s").to_f64
        end
      end
    end
  end
end
