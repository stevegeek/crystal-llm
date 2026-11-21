# ported from lib/ruby_llm/protocols/vertexai/text_to_speech.rb @ ruby_llm 2.2.3
require "base64"
require "json"

module CrystalLLM
  module Protocols
    module VertexAI
      # Google Cloud Text-to-Speech, served from the endpoint of the
      # configured location. A voice name is locale, model, and voice:
      # de-DE-Chirp3-HD-Leda speaks German, and a bare Leda on Chirp3-HD is
      # en-US-Chirp3-HD-Leda.
      #
      # Divergence from ruby_llm: `speech_url` is "./text:synthesize", which
      # resolves under the API base as Faraday resolves "text:synthesize".
      class TextToSpeech < Protocol
        MODELS = %w[Chirp3-HD]

        DEFAULT_VOICE  = "Charon"
        DEFAULT_LOCALE = "en-US"
        DEFAULT_FORMAT = "mp3"

        # CrystalLLM format names in Cloud Text-to-Speech's audioEncoding
        # vocabulary. LINEAR16, MULAW, and ALAW come back in a WAV container.
        ENCODINGS = {
          "mp3"   => "MP3",
          "wav"   => "LINEAR16",
          "opus"  => "OGG_OPUS",
          "mulaw" => "MULAW",
          "alaw"  => "ALAW",
        }

        # Request fields that choose the text, voice, or encoding CrystalLLM
        # reports, which provider_options may not replace in either JSON
        # spelling (languageCode or language_code).
        RESERVED_OPTIONS = {
          "input"       => %w[text ssml markup multispeakermarkup],
          "voice"       => %w[name languagecode customvoice voiceclone],
          "audioconfig" => %w[audioencoding],
        }

        MIME_TYPES = {
          "opus"  => "audio/ogg",
          "mulaw" => "audio/wav",
          "alaw"  => "audio/wav",
        }

        @speech_characters : Int32? = nil

        def initialize(provider : Provider, model : Model? = nil)
          super
          @connection = (provider.as?(Providers::VertexAI) || raise ArgumentError.new("#{self.class} needs a Vertex AI provider")).text_to_speech_connection
        end

        # Written as a relative path: a bare "text:synthesize" would read as a
        # URL whose scheme is "text".
        def speech_url(*, model : String?) : String
          "./text:synthesize"
        end

        def speak(input : String, *, model : String?, voice : String?, format : String?,
                  provider_options : Payload = Payload.new, on_chunk : Proc(SpeechChunk, Nil)? = nil) : CrystalLLM::Speech
          @speech_characters = input.size
          super
        end

        def render_speech_payload(input : String, *, model : String?, voice : String?, format : String?,
                                  provider_options : Payload = Payload.new) : Body
          reject_reserved_options(provider_options)

          name = voice_name(voice, model)
          payload = json(
            input: {text: input},
            voice: {languageCode: name.split('-').first(2).join('-'), name: name},
            audioConfig: {audioEncoding: encoding_for(format)}
          )
          Support::Utils.deep_merge(payload, provider_options)
        end

        def parse_speech_response(response : Transport::Response, *, model : String?, voice : String?,
                                  format : String?) : CrystalLLM::Speech
          audio = Support::JSONValue.string?(response.body.as_h?.try(&.["audioContent"]?))
          raise Error.new("Cloud Text-to-Speech returned no audio", response: response) unless audio

          format = format_for(format)
          CrystalLLM::Speech.new(data: Base64.decode(audio), model: model, voice: voice_name(voice, model),
            format: format, mime_type: MIME_TYPES[format]?, characters: @speech_characters)
        end

        private def reject_reserved_options(options : Payload) : Nil
          reserved = options.flat_map do |section, fields|
            keys = RESERVED_OPTIONS[field_key(section)]?
            entries = fields.as_h?
            next [] of String unless keys && entries

            entries.keys.select { |key| keys.includes?(field_key(key)) }.map { |key| "#{section}.#{key}" }
          end
          return if reserved.empty?

          raise ArgumentError.new("Use the input, voice:, and format: arguments instead of provider_options for " \
                                  "#{reserved.join(", ")}")
        end

        private def field_key(key : String) : String
          key.delete('_').downcase
        end

        private def voice_name(voice : String?, model : String?) : String
          voice = voice || DEFAULT_VOICE
          voice.includes?('-') ? voice : "#{DEFAULT_LOCALE}-#{model}-#{voice}"
        end

        private def encoding_for(format : String?) : String
          format = format_for(format)
          ENCODINGS.fetch(format, format.upcase)
        end

        private def format_for(format : String?) : String
          format = format || DEFAULT_FORMAT
          ENCODINGS.key_for?(format.upcase) || format.downcase
        end
      end
    end
  end
end
