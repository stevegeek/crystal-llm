# ported from lib/ruby_llm/providers/openrouter/speech.rb @ ruby_llm 2.3.0
require "json"

module CrystalLLM
  module Providers
    class OpenRouter < Provider
      # Speech generation methods for the OpenRouter API integration.
      # Voices are model-specific across OpenRouter's TTS catalog, so no
      # default voice is assumed.
      module Speech
        def render_voice_sample(sample) : Protocol::Payload
          attachment = Attachment.wrap(sample, config: @config).first
          source = attachment.url_or_data_uri
          audio = attachment.url? ? json(url: source) : json(data: source)
          json(input_references: [{type: "input_audio", input_audio: audio}])
        end

        def render_speech_payload(input : String, *, model : String?, voice : String?, format : String?,
                                  provider_options : Protocol::Payload = Protocol::Payload.new) : Protocol::Body
          compact(json(
            model: model,
            input: input,
            voice: voice,
            response_format: format || "mp3"
          )).merge(provider_options)
        end

        def parse_speech_response(response : Transport::Response, *, model : String?, voice : String?,
                                  format : String?) : CrystalLLM::Speech
          CrystalLLM::Speech.new(
            data: response.body_bytes,
            model: model,
            voice: voice,
            format: format || "mp3"
          )
        end
      end
    end
  end
end
