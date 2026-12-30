# ported from lib/ruby_llm/providers/gpustack/transcription.rb @ ruby_llm 2.3.0
require "json"

module CrystalLLM
  module Providers
    class GPUStack < Provider
      # GPUStack's vLLM transcription stream uses Chat Completions deltas.
      module Transcription
        # Usage may follow the finish reason in an event of its own, so only
        # the end of the stream can say the transcript is done.
        def stream_transcription(payload : Protocol::Body, *, model : String?,
                                 &block : TranscriptionChunk ->) : CrystalLLM::Transcription
          last : TranscriptionChunk? = nil
          request = case payload
                    in Protocol::Payload
                      {"stream_include_usage" => JSON::Any.new("true")}.merge(payload)
                    in Transport::Multipart::Form
                      form = Transport::Multipart::Form.new
                      form["stream_include_usage"] = "true"
                      payload.each { |name, value| form[name] = value }
                      form
                    end
          result = super(request, model: model) do |chunk|
            last = chunk
            block.call(chunk) unless chunk.done?
          end
          block.call(TranscriptionChunk.new(type: TranscriptionChunk::DONE, text: result.text,
            raw: last.try(&.raw)))
          result
        end

        private def build_transcription_chunk(data : Hash(String, JSON::Any)) : TranscriptionChunk
          return super unless data.has_key?("choices")

          choice = data["choices"].as_a?.try(&.first?)

          TranscriptionChunk.new(
            type: choice ? TranscriptionChunk::DELTA : TranscriptionChunk::DONE,
            delta: Support::JSONValue.string?(Support::JSONValue.dig?(choice, "delta", "content")),
            raw: data
          )
        end
      end
    end
  end
end
