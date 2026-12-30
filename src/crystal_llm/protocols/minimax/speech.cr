# ported from lib/ruby_llm/protocols/minimax/speech.rb @ ruby_llm 2.3.0
require "json"

module CrystalLLM
  module Protocols
    class MiniMax < Protocol
      # Synchronous text to speech on v1/t2a_v2, which returns the audio
      # hex-encoded inside a JSON body.
      module Speech
        DEFAULT_VOICE  = "English_expressive_narrator"
        DEFAULT_FORMAT = "mp3"

        @effective_voice : String? = nil

        def speech_url(*, model : String?) : String
          media_url("v1/t2a_v2")
        end

        def render_speech_payload(input : String, *, model : String?, voice : String?, format : String?,
                                  provider_options : Payload = Payload.new) : Body
          payload = json(
            model: model,
            text: input,
            stream: false,
            output_format: "hex",
            voice_setting: {voice_id: voice || DEFAULT_VOICE},
            audio_setting: {format: format || DEFAULT_FORMAT}
          )
          rendered = Support::Utils.deep_merge(payload, provider_options)
          @effective_voice = Support::JSONValue.string?(Support::JSONValue.dig?(rendered, "voice_setting", "voice_id"))
          rendered
        end

        def parse_speech_response(response : Transport::Response, *, model : String?, voice : String?,
                                  format : String?) : CrystalLLM::Speech
          body = response.body
          audio = Support::JSONValue.string?(Support::JSONValue.dig?(body, "data", "audio"))
          raise Error.new("MiniMax did not return audio", response: response) unless audio

          CrystalLLM::Speech.new(
            data: decode_speech_audio(audio),
            model: model,
            voice: @effective_voice || voice || DEFAULT_VOICE,
            format: Support::JSONValue.string?(Support::JSONValue.dig?(body, "extra_info", "audio_format")) ||
                    format || DEFAULT_FORMAT,
            characters: Support::JSONValue.integer?(Support::JSONValue.dig?(body, "extra_info", "usage_characters"))
          )
        end

        # Ruby's `[audio].pack('H*')`, or the audio fetched when the request
        # asked for a URL.
        private def decode_speech_audio(audio : String) : Bytes
          return Transport::Connection.download(audio, @config) if audio.starts_with?("http")

          audio.hexbytes
        end
      end
    end
  end
end
