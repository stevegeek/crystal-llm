# ported from lib/ruby_llm/providers/openai/speech.rb @ ruby_llm 2.3.0
require "json"

module CrystalLLM
  module Providers
    class OpenAI < Provider
      # OpenAI's speech dialect, which names a custom voice with an object
      # holding its id and a built-in voice by name.
      module Speech
        @effective_voice : String? = nil

        def render_speech_payload(input : String, *, model : String?, voice : String?, format : String?,
                                  provider_options : Protocol::Payload = Protocol::Payload.new) : Protocol::Body
          payload = super(input, model: model, voice: voice, format: format,
            provider_options: Protocol::Payload.new).as(Protocol::Payload)
          payload["voice"] = json_value({id: voice}) if voice.to_s.starts_with?("voice_")
          rendered = Support::Utils.deep_merge(payload, provider_options)
          effective = rendered["voice"]?
          custom = effective.try(&.as_h?)
          @effective_voice = Support::JSONValue.string?(custom ? custom["id"]? : effective)
          rendered
        end

        def parse_speech_response(response : Transport::Response, *, model : String?, voice : String?,
                                  format : String?) : CrystalLLM::Speech
          super(response, model: model, voice: @effective_voice || voice, format: format)
        end
      end
    end
  end
end
