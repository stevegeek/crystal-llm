# ported from lib/ruby_llm/providers/gpustack/speech.rb @ ruby_llm 2.2.3
require "json"

module CrystalLLM
  module Providers
    class GPUStack < Provider
      # GPUStack's vLLM speech endpoint requires an explicit stream flag.
      module Speech
        def stream_speech(payload : Protocol::Body, *, model : String?, voice : String?, format : String?,
                          &block : SpeechChunk ->) : CrystalLLM::Speech
          format ||= "pcm"
          request = payload.dup
          case request
          in Protocol::Payload
            request["stream"] = JSON::Any.new(true)
            request["response_format"] = JSON::Any.new(format)
          in Transport::Multipart::Form
            request["stream"] = true
            request["response_format"] = format
          end
          super(request, model: model, voice: voice, format: format) { |chunk| block.call(chunk) }
        end
      end
    end
  end
end
