# ported from lib/ruby_llm/providers/elevenlabs.rb @ ruby_llm 2.3.0
require "../protocols/elevenlabs"

# The options `register` defines at runtime in ruby_llm.
class CrystalLLM::Configuration
  nilable_string_option elevenlabs_api_key
  nilable_string_option elevenlabs_api_base
  nilable_string_option elevenlabs_protocol
end

module CrystalLLM
  module Providers
    # Integrates ElevenLabs speech, transcription, music, sound effects,
    # ElevenAgents, and Image & Video APIs.
    class ElevenLabs < Provider
      protocol :elevenlabs, Protocols::ElevenLabs
      protocol :flows, Protocols::ElevenLabs::Flows
      protocol :files, Protocols::ElevenLabs::Assets
      protocol :voices, Protocols::ElevenLabs::Voices

      def api_base : String
        configured_api_base("elevenlabs_api_base", "https://api.elevenlabs.io",
          endpoints: /\/v1\/(?:speech-to-text\z|text-to-speech\/.*\z)/)
      end

      def headers : Hash(String, String)
        {"xi-api-key" => @config.elevenlabs_api_key.to_s}
      end

      def self.configuration_options : Array(String)
        %w[elevenlabs_api_key elevenlabs_api_base]
      end

      def self.configuration_requirements : Array(String)
        %w[elevenlabs_api_key]
      end

      private def resolve_protocol(name : String | Symbol | Nil, model : Model?,
                                   request : Request = Request.new) : Protocol.class
        name ||= "flows" if %w[paint animate].includes?(request.operation)
        super
      end
    end
  end

  Provider.register :elevenlabs, Providers::ElevenLabs
end
