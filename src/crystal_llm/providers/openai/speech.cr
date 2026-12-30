# ported from lib/ruby_llm/providers/openai/speech.rb @ ruby_llm 2.3.0
require "json"

module CrystalLLM
  module Providers
    class OpenAI < Provider
      # OpenAI's speech dialect, which names a custom voice with an object
      # holding its id and a built-in voice by name.
      module Speech
        # The voice the last request named, whoever set it.
        @effective_voice : String? = nil

        def render_speech_payload(input : String, *, model : String?, voice : String?, format : String?,
                                  provider_options : Protocol::Payload = Protocol::Payload.new) : Protocol::Body
          rendered = super(input, model: model, voice: voice, format: format)
          return rendered unless rendered.is_a?(Protocol::Payload)

          rendered["voice"] = json_value({id: voice}) if voice.try(&.starts_with?("voice_"))
          payload = Support::Utils.deep_merge(rendered, provider_options)
          effective = payload["voice"]?
          @effective_voice = Support::JSONValue.string?(effective.try(&.as_h?).try(&.["id"]?) || effective)
          payload
        end

        def parse_speech_response(response : Transport::Response, *, model : String?, voice : String?,
                                  format : String?) : CrystalLLM::Speech
          super(response, model: model, voice: @effective_voice || voice, format: format)
        end
      end
    end
  end
end
