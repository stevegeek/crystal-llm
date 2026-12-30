# ported from lib/ruby_llm/protocols/elevenlabs/compositions.rb @ ruby_llm 2.3.0
require "json"

module CrystalLLM
  module Protocols
    class ElevenLabs < Protocol
      # Music and sound effects for the ElevenLabs API. Music models post to
      # v1/music, or v1/music/stream when streamed, and sound effect models
      # to v1/sound-generation, which does not stream. Both return raw audio
      # in the output_format query value, which defaults to MP3.
      module Compositions
        SOUND_EFFECT_MODEL_PREFIX = "eleven_text_to_sound"

        def rejected_options(operation : String) : Array(String)
          operation == "compose" ? ["with"] : super
        end

        def composition_url(*, model : String?, duration : Float64? = nil, format : String? = nil,
                            streaming : Bool = false) : String
          path = if sound_effect_model?(model)
                   "v1/sound-generation"
                 elsif streaming
                   "v1/music/stream"
                 else
                   "v1/music"
                 end
          return path unless format

          "#{path}?output_format=#{Speech.encode_uri_component(output_format_for(format))}"
        end

        def render_composition_payload(prompt : String, *, model : String?, duration : Float64? = nil,
                                       format : String? = nil,
                                       with attachments : Array(Attachment) = [] of Attachment,
                                       provider_options : Payload = Payload.new) : Payload
          sent = Support::JSONValue.string?(provider_options["model_id"]?) || model
          payload = if sound_effect_model?(sent)
                      json(text: prompt, model_id: model, duration_seconds: duration)
                    else
                      json(prompt: prompt, model_id: model,
                        music_length_ms: duration.try { |seconds| (seconds * 1000).round.to_i64 })
                    end

          Support::Utils.deep_merge(compact(payload), provider_options)
        end

        def composition_identity(payload : Payload, *, model : String?, duration : Float64?) : {String?, Float64?}
          seconds = Support::JSONValue.float?(payload["duration_seconds"]?)
          seconds ||= Support::JSONValue.float?(payload["music_length_ms"]?).try { |length| length / 1000 }
          {Support::JSONValue.string?(payload["model_id"]?) || model, seconds}
        end

        def parse_composition_response(response : Transport::Response, *, model : String?, duration : Float64? = nil,
                                       format : String? = nil) : Composition
          Composition.new(data: response.body_bytes, model: model, duration: duration,
            format: composition_container(format))
        end

        def stream_composition(payload : Payload, *, model : String?, duration : Float64?, format : String?,
                               &block : CompositionChunk ->) : Composition
          if sound_effect_model?(model)
            raise Error.new("#{@provider.name} doesn't stream sound effects. Call CrystalLLM.compose without a block.")
          end

          container = composition_container(format)
          url = composition_url(model: model, format: format, streaming: true)
          response = stream_binary(url, payload) do |data|
            chunk = CompositionChunk.new(data: data, format: container)
            @usage_tracker.try(&.observe(chunk))
            block.call(chunk)
          end
          parse_composition_response(response, model: model, duration: duration, format: format)
        end

        private def composition_container(format : String?) : String
          format ? container_for(format) : "mp3"
        end

        private def sound_effect_model?(model : String?) : Bool
          model.to_s.starts_with?(SOUND_EFFECT_MODEL_PREFIX)
        end
      end
    end
  end
end
