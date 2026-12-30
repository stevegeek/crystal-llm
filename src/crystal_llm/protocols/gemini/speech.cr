# ported from lib/ruby_llm/protocols/gemini/speech.rb @ ruby_llm 2.3.0
require "base64"
require "json"

module CrystalLLM
  module Protocols
    class Gemini < Protocol
      # Speech generation methods for the Gemini API implementation.
      module Speech
        DEFAULT_VOICE = "Kore"
        CUSTOM_VOICE  = /\Avoice(?:key)?_/

        def speech_url(*, model : String?) : String
          "models/#{model}:generateContent"
        end

        def render_speech_payload(input : String, *, model : String?, voice : String?, format : String?,
                                  provider_options : Payload = Payload.new) : Body
          unless format.nil? || format == "pcm"
            raise ArgumentError.new("Gemini speech returns PCM audio and does not accept format #{format.inspect}")
          end

          payload = json(
            contents: [{role: "user", parts: [{text: input}]}],
            generationConfig: {
              responseModalities: ["AUDIO"],
              speechConfig:       {voiceConfig: render_voice_config(voice)},
            },
            model: model
          )

          Support::Utils.deep_merge(payload, provider_options)
        end

        def render_voice_config(voice : String?) : Payload
          return json(voice: voice) if voice && voice.matches?(CUSTOM_VOICE)

          json(prebuiltVoiceConfig: {voiceName: voice || DEFAULT_VOICE})
        end

        def parse_speech_response(response : Transport::Response, *, model : String?, voice : String?,
                                  format : String?) : CrystalLLM::Speech
          audio = Support::JSONValue.string?(
            truthy_value(dig(response.body, "candidates", 0, "content", "parts", 0, "inlineData", "data")))
          raise Error.new("Unexpected response format from Gemini speech generation API") unless audio

          CrystalLLM::Speech.new(
            data: Base64.decode(audio),
            model: model,
            voice: voice || DEFAULT_VOICE,
            format: "pcm",
            input_tokens: Support::JSONValue.integer?(dig(response.body, "usageMetadata", "promptTokenCount")),
            output_tokens: Support::JSONValue.integer?(dig(response.body, "usageMetadata", "candidatesTokenCount"))
          )
        end
      end
    end
  end
end
