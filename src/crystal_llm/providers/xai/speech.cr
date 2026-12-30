# ported from lib/ruby_llm/providers/xai/speech.rb @ ruby_llm 2.3.0
require "json"

module CrystalLLM
  module Providers
    class XAI < Provider
      # Speech dialect for the xAI Voice API. The /v1/tts endpoint is
      # model-less: it takes text, voice_id, and a required language
      # (defaulted to auto-detection) and returns raw audio bytes.
      module Speech
        def speech_url(*, model : String?) : String
          "tts"
        end

        def render_speech_payload(input : String, *, model : String?, voice : String?, format : String?,
                                  provider_options : Protocol::Payload = Protocol::Payload.new) : Protocol::Body
          payload = compact(json(
            text: input,
            voice_id: voice,
            language: "auto"
          ))
          payload["output_format"] = json_value({codec: format}) if format
          Support::Utils.deep_merge(payload, provider_options)
        end

        def parse_speech_response(response : Transport::Response, *, model : String?, voice : String?,
                                  format : String?) : CrystalLLM::Speech
          CrystalLLM::Speech.new(
            data: response.body_bytes,
            model: model,
            voice: voice || "eve",
            format: format || "mp3",
            characters: @speech_characters
          )
        end

        def stream_speech(payload : Protocol::Body, *, model : String?, voice : String?, format : String?,
                          &block : SpeechChunk ->) : CrystalLLM::Speech
          with_timestamps = case payload
                            in Protocol::Payload          then Support::JSONValue.truthy?(payload["with_timestamps"]?)
                            in Transport::Multipart::Form then !!payload["with_timestamps"]?
                            end
          raise ArgumentError.new("xAI streaming speech does not accept with_timestamps") if with_timestamps

          stream_speech_response(speech_url(model: model), payload, model: model, voice: voice, format: format, &block)
        end
      end
    end
  end
end
