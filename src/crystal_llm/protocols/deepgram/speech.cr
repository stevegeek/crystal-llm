# ported from lib/ruby_llm/protocols/deepgram/speech.rb @ ruby_llm 2.2.3
require "json"
require "uri"

module CrystalLLM
  module Protocols
    class Deepgram < Protocol
      # Speech dialect for the Deepgram text-to-speech API. Deepgram names
      # the voice inside the model id, so aura-2-thalia-en is the Thalia
      # voice of Aura 2: asking for a `voice:` swaps that segment of the
      # model id. The container is an encoding query value, the body carries
      # only the text, and the response is raw audio bytes.
      module Speech
        DEFAULT_FORMAT = "mp3"

        # CrystalLLM format names in Deepgram's encoding vocabulary. Deepgram
        # wraps linear16 in a WAV header unless the container is turned off,
        # and the compressed encodings carry their own.
        OUTPUT_FORMATS = {
          "aac"   => {"encoding" => "aac"},
          "alaw"  => {"encoding" => "alaw", "container" => "wav"},
          "flac"  => {"encoding" => "flac"},
          "mp3"   => {"encoding" => "mp3"},
          "mulaw" => {"encoding" => "mulaw", "container" => "wav"},
          "opus"  => {"encoding" => "opus"},
          "pcm"   => {"encoding" => "linear16", "container" => "none"},
          "wav"   => {"encoding" => "linear16", "container" => "wav"},
        }

        @speech_characters : Int32? = nil

        def speak(input : String, *, model : String?, voice : String?, format : String?,
                  provider_options : Payload = Payload.new,
                  on_chunk : Proc(SpeechChunk, Nil)? = nil) : CrystalLLM::Speech
          @speech_characters = input.size
          track_usage("speech") do |tracker|
            spoken_model = speech_model_for(model, voice)
            payload = render_speech_payload(input, model: spoken_model, voice: voice, format: format)
            url = speech_url(model: spoken_model, format: format, provider_options: provider_options)
            if on_chunk
              stream_speech_response(url, payload, model: spoken_model, voice: voice_for(spoken_model),
                format: format) { |chunk| on_chunk.call(chunk) }
            else
              response = @connection.post url, payload, usage: tracker
              parse_speech_response(response, model: spoken_model, voice: voice_for(spoken_model), format: format)
            end
          end
        end

        def speech_url(*, model : String?, format : String? = nil, provider_options : Payload = Payload.new) : String
          "v1/speak?#{encode_query(speech_params(model: model, format: format, provider_options: provider_options))}"
        end

        def speech_params(*, model : String?, format : String? = nil,
                          provider_options : Payload = Payload.new) : Payload
          encoding = OUTPUT_FORMATS.fetch(format_for(format)) { {"encoding" => format_for(format)} }
          params = json(model: model)
          encoding.each { |name, value| params[name] = JSON::Any.new(value) }
          compact(params.merge(provider_options))
        end

        def render_speech_payload(input : String, *, model : String?, voice : String?, format : String?,
                                  provider_options : Payload = Payload.new) : Body
          json(text: input)
        end

        def parse_speech_response(response : Transport::Response, *, model : String?, voice : String?,
                                  format : String?) : CrystalLLM::Speech
          CrystalLLM::Speech.new(
            data: response.body_bytes,
            model: model,
            voice: voice,
            format: format_for(format),
            characters: @speech_characters
          )
        end

        # Puts *voice* into the voice segment of *model*, so Aura 2 with
        # voice "zeus" is aura-2-zeus-en. A voice that already names a whole
        # model is used as it stands.
        def speech_model_for(model : String?, voice : String?) : String?
          return model unless voice

          segments = model.to_s.split('-')
          return voice if voice.includes?('-') || segments.size < 3

          (segments[0..-3] + [voice, segments[-1]]).join('-')
        end

        # The voice segment of a Deepgram model id, so aura-2-thalia-en
        # speaks as "thalia".
        def voice_for(model : String?) : String?
          segments = model.to_s.split('-')
          segments[-2] if segments.size >= 3
        end

        def format_for(format : String?) : String
          format || DEFAULT_FORMAT
        end
      end
    end
  end
end
