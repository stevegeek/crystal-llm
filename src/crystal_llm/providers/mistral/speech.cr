# ported from lib/ruby_llm/providers/mistral/speech.rb @ ruby_llm 2.3.0
require "base64"
require "json"

module CrystalLLM
  module Providers
    class Mistral < Provider
      # Speech dialect for the Mistral API, which requires a voice from its own
      # catalog and returns JSON with base64 audio instead of raw bytes.
      module Speech
        def render_voice_sample(sample) : Protocol::Payload
          json(ref_audio: Attachment.wrap(sample, config: @config).first.encoded)
        end

        def stream_speech(payload : Protocol::Body, *, model : String?, voice : String?, format : String?,
                          &block : SpeechChunk ->) : CrystalLLM::Speech
          audio = IO::Memory.new
          final = nil
          request = payload.dup
          case request
          in Protocol::Payload          then request["stream"] = JSON::Any.new(true)
          in Transport::Multipart::Form then request["stream"] = true
          end

          response = stream_events(speech_url(model: model), request) do |event|
            case event["type"]?.try(&.as_s?)
            when "speech.audio.delta"
              data = Base64.decode(event["audio_data"].as_s)
              audio.write(data)
              block.call SpeechChunk.new(data: data, format: format || "mp3") unless data.empty?
            when "speech.audio.done"
              final = event
            end
          end
          finished = final
          unless finished
            raise ConnectionError.new("Mistral speech stream ended before its completion event", response: response)
          end

          usage = finished["usage"]?.try(&.as_h?) || {} of String => JSON::Any
          CrystalLLM::Speech.new(data: audio.to_slice, model: model, voice: voice, format: format || "mp3",
            input_tokens: Support::JSONValue.integer?(usage["prompt_tokens"]?),
            output_tokens: Support::JSONValue.integer?(usage["completion_tokens"]?))
        end

        def render_speech_payload(input : String, *, model : String?, voice : String?, format : String?,
                                  provider_options : Protocol::Payload = Protocol::Payload.new) : Protocol::Body
          compact(json(
            model: model,
            input: input,
            voice_id: voice,
            response_format: format
          )).merge(provider_options)
        end

        def parse_speech_response(response : Transport::Response, *, model : String?, voice : String?,
                                  format : String?) : CrystalLLM::Speech
          encoded = Support::JSONValue.string?(Support::JSONValue.dig?(response.body, "audio_data")).to_s
          CrystalLLM::Speech.new(
            data: lenient_base64(encoded),
            model: model,
            voice: voice,
            format: format || "mp3"
          )
        end

        # Ruby's `Base64.decode64`: whatever the text decodes to, and nothing
        # for text that is not Base64.
        private def lenient_base64(encoded : String) : Bytes
          Base64.decode(encoded)
        rescue Base64::Error
          Bytes.empty
        end
      end
    end
  end
end
