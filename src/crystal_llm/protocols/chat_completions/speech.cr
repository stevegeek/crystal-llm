# ported from lib/ruby_llm/protocols/chat_completions/speech.rb @ ruby_llm 2.3.0
require "json"

module CrystalLLM
  module Protocols
    class ChatCompletions < Protocol
      # Speech generation methods for the OpenAI API integration.
      module Speech
        @speech_characters : Int32? = nil

        def speak(input : String, *, model : String?, voice : String?, format : String?,
                  provider_options : Payload = Payload.new,
                  on_chunk : Proc(SpeechChunk, Nil)? = nil) : CrystalLLM::Speech
          @speech_characters = input.size
          super
        end

        def speech_url(*, model : String?) : String
          "audio/speech"
        end

        def stream_speech(payload : Body, *, model : String?, voice : String?, format : String?,
                          &block : SpeechChunk ->) : CrystalLLM::Speech
          stream_speech_response(speech_url(model: model), payload, model: model, voice: voice, format: format, &block)
        end

        def render_speech_payload(input : String, *, model : String?, voice : String?, format : String?,
                                  provider_options : Payload = Payload.new) : Body
          compact(json(
            model: model,
            input: input,
            voice: voice || "alloy",
            response_format: format
          )).merge(provider_options)
        end

        def parse_speech_response(response : Transport::Response, *, model : String?, voice : String?,
                                  format : String?) : CrystalLLM::Speech
          resolved_format = format || "mp3"

          CrystalLLM::Speech.new(
            data: response.body_bytes,
            model: model,
            voice: voice || "alloy",
            format: resolved_format,
            characters: @speech_characters
          )
        end
      end
    end
  end
end
