# ported from lib/ruby_llm/providers/mistral/transcription.rb @ ruby_llm 2.3.0
require "json"

module CrystalLLM
  module Providers
    class Mistral < Provider
      # Transcription dialect for the Mistral audio API. Requesting speaker
      # labels turns on diarization, which labels each segment with a
      # speaker id; a prompt rides along as context biasing terms.
      module Transcription
        STREAM_TYPES = {
          "transcription.text.delta" => CrystalLLM::TranscriptionChunk::DELTA,
          "transcription.segment"    => CrystalLLM::TranscriptionChunk::SEGMENT,
          "transcription.done"       => CrystalLLM::TranscriptionChunk::DONE,
        }

        def render_transcription_options(*, timestamps : Protocol::Timestamps, format : String? = nil,
                                         streaming : Bool = false) : Protocol::Payload
          return Protocol::Payload.new if timestamps.nil?
          unless (timestamps.is_a?(String) || timestamps.is_a?(Symbol)) && timestamps.to_s == "segment"
            raise ArgumentError.new("Mistral transcription timestamps must be segment")
          end

          json(timestamp_granularities: ["segment"])
        end

        def rejected_options(operation : String) : Array(String)
          operation == "transcribe" ? %w[format speaker_references named_speakers] : super
        end

        def render_transcription_payload(file_part : Transport::Multipart::FilePart, *, model : String?,
                                         language : CrystalLLM::Transcription::Language?, format : String? = nil,
                                         speaker_names : Array(String)? = nil,
                                         speaker_references : Array(Attachment)? = nil,
                                         provider_options : Protocol::Payload = Protocol::Payload.new,
                                         prompt : String? = nil, temperature : Float64? = nil) : Protocol::Body
          form = Transport::Multipart::Form.new
          form["model"] = model if model
          form["file"] = file_part
          form["language"] = CrystalLLM::Transcription.language_field(language) if language
          form["temperature"] = temperature if temperature
          form["context_bias"] = [prompt.as(Transport::Multipart::Value)] if prompt
          if speaker_names
            form["diarize"] = true
            form["timestamp_granularities"] = ["segment".as(Transport::Multipart::Value)]
          end
          provider_options.each { |name, value| form[name] = Transport::Multipart.from_json(value) }
          form
        end

        private def build_transcription_chunk(data : Hash(String, JSON::Any)) : TranscriptionChunk
          type = data["type"]?.try(&.as_s?).try { |name| STREAM_TYPES[name]? }
          return super unless type

          text = Support::JSONValue.string?(data["text"]?)
          TranscriptionChunk.new(
            type: type,
            delta: type == TranscriptionChunk::DELTA ? text : nil,
            text: type == TranscriptionChunk::DONE ? text : nil,
            segment: type == TranscriptionChunk::SEGMENT ? data.reject("type") : nil,
            raw: data
          )
        end

        private def transcription_duration(usage : Hash(String, JSON::Any)) : Float64?
          Support::JSONValue.float?(usage["prompt_audio_seconds"]?) || super
        end

        # Mistral bills transcription by audio length.
        private def billed_audio_seconds(usage : Hash(String, JSON::Any), duration : Float64? = nil) : Float64?
          Support::JSONValue.float?(usage["prompt_audio_seconds"]?) || super
        end

        # Mistral does not charge for the token counts it reports next to
        # the billed audio length, so they stay out of Tokens.
        private def transcription_tokens(usage : Hash(String, JSON::Any))
          return super unless truthy_value(usage["prompt_audio_seconds"]?)

          {input_tokens: nil.as(Int64?), output_tokens: nil.as(Int64?)}
        end
      end
    end
  end
end
