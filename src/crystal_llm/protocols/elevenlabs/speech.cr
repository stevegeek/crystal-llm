# ported from lib/ruby_llm/protocols/elevenlabs/speech.rb @ ruby_llm 2.3.0
require "json"

module CrystalLLM
  module Protocols
    class ElevenLabs < Protocol
      # Speech dialect for the ElevenLabs text-to-speech API. The voice id
      # is a path segment and the container is an output_format query
      # value, so the endpoint cannot be named without the voice and format
      # the caller asked for. The response is raw audio bytes.
      module Speech
        DEFAULT_VOICE         = "JBFqnCBsd6RMkjVDRZzb"
        DEFAULT_OUTPUT_FORMAT = "mp3_44100_128"

        OUTPUT_FORMATS = {
          "alaw" => "alaw_8000",
          "mp3"  => "mp3_44100_128",
          "opus" => "opus_48000_128",
          "pcm"  => "pcm_44100",
          "ulaw" => "ulaw_8000",
          "wav"  => "wav_44100",
        }

        @speech_characters : Int32? = nil

        def speak(input : String, *, model : String?, voice : String?, format : String?,
                  provider_options : Payload = Payload.new,
                  on_chunk : Proc(SpeechChunk, Nil)? = nil) : CrystalLLM::Speech
          @speech_characters = input.size
          track_usage("speech") do |tracker|
            payload = render_speech_payload(input, model: model, voice: voice, format: format,
              provider_options: provider_options)
            if on_chunk
              url = speech_url(voice: voice, format: format, streaming: true)
              stream_speech_response(url, payload, model: model, voice: voice, format: format) do |chunk|
                on_chunk.call(chunk)
              end
            else
              response = @connection.post speech_url(voice: voice, format: format), payload, usage: tracker
              parse_speech_response(response, model: model, voice: voice, format: format)
            end
          end
        end

        def speech_url(*, voice : String? = nil, format : String? = nil, streaming : Bool = false) : String
          path = "v1/text-to-speech/#{Speech.encode_uri_component(voice || DEFAULT_VOICE).gsub(".", "%2E")}"
          path += "/stream" if streaming
          "#{path}?output_format=#{Speech.encode_uri_component(output_format_for(format))}"
        end

        def render_speech_payload(input : String, *, model : String?, voice : String?, format : String?,
                                  provider_options : Payload = Payload.new) : Body
          Support::Utils.deep_merge(json(text: input, model_id: model), provider_options)
        end

        def parse_speech_response(response : Transport::Response, *, model : String?, voice : String?,
                                  format : String?) : CrystalLLM::Speech
          CrystalLLM::Speech.new(
            data: response.body_bytes,
            model: model,
            voice: voice || DEFAULT_VOICE,
            format: container_for(format),
            characters: @speech_characters
          )
        end

        def output_format_for(format : String?) : String
          return DEFAULT_OUTPUT_FORMAT unless format

          OUTPUT_FORMATS.fetch(format, format)
        end

        def container_for(format : String?) : String
          output_format_for(format).split('_').first
        end

        # Ruby's `URI.encode_uri_component`: every byte but ASCII letters,
        # digits, and `*-._` is percent-encoded, a space as %20.
        def self.encode_uri_component(text : String) : String
          String.build do |io|
            text.each_byte do |byte|
              char = byte.unsafe_chr
              if char.ascii_alphanumeric? || "*-._".includes?(char)
                io << char
              else
                io << '%' << byte.to_s(16, upcase: true).rjust(2, '0')
              end
            end
          end
        end
      end
    end
  end
end
