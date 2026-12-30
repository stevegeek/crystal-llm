# ported from lib/ruby_llm/providers/ollama/speech.rb @ ruby_llm 2.3.0
require "json"

module CrystalLLM
  module Providers
    class Ollama < Provider
      # Ollama's dialect of speech generation. Its voices come from each model,
      # so a call with no voice leaves the choice to the model, and it answers
      # with WAV unless asked for PCM.
      module Speech
        DEFAULT_VOICE  = "default"
        DEFAULT_FORMAT = "wav"

        def render_speech_payload(input : String, *, model : String?, voice : String?, format : String?,
                                  provider_options : Protocol::Payload = Protocol::Payload.new) : Protocol::Body
          compact(json(model: model, input: input, voice: voice, response_format: format)).merge(provider_options)
        end

        def parse_speech_response(response : Transport::Response, *, model : String?, voice : String?,
                                  format : String?) : CrystalLLM::Speech
          CrystalLLM::Speech.new(data: response.body_bytes, model: model, voice: voice || DEFAULT_VOICE,
            format: format || DEFAULT_FORMAT, characters: @speech_characters)
        end
      end
    end
  end
end
