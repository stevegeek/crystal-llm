# ported from lib/ruby_llm/protocols/elevenlabs/models.rb @ ruby_llm 2.3.0
require "json"

module CrystalLLM
  module Protocols
    class ElevenLabs < Protocol
      # Model catalog for ElevenLabs. GET v1/models returns a bare array of
      # the speech synthesis models and leaves out the Scribe transcription,
      # music, and sound effect models, so those are appended from the
      # published API reference.
      module Models
        TRANSCRIPTION_MODELS = {
          "scribe_v2"          => "Scribe v2",
          "scribe_v2_realtime" => "Scribe v2 Realtime",
        }

        COMPOSITION_MODELS = {
          "music_v1"                => "eleven_music",
          "music_v2"                => "eleven_music",
          "music_v2_5"              => "eleven_music",
          "eleven_text_to_sound_v2" => "eleven_sound",
          "eleven_text_to_sound_v3" => "eleven_sound",
        }

        def models_url : String
          "v1/models"
        end

        def parse_list_models_response(response : Transport::Response, slug : String) : Array(Model)
          listed = (response.body.as_a? || [] of JSON::Any).map do |data|
            fields = data.as_h? || Payload.new
            build_model(Support::JSONValue.string?(fields["model_id"]?).to_s, slug,
              name: Support::JSONValue.string?(fields["name"]?),
              description: Support::JSONValue.string?(fields["description"]?), data: fields)
          end
          listed_ids = listed.map(&.id)

          transcription_models = TRANSCRIPTION_MODELS.reject(listed_ids).map do |model_id, name|
            build_model(model_id, slug, name: name, transcription: true)
          end
          composition_models = COMPOSITION_MODELS.reject(listed_ids).map do |model_id, family|
            Model.build(id: model_id, name: model_id, provider: slug, family: family, pricing: Payload.new,
              modalities: Model::Modalities.new(input: %w[text], output: %w[audio]))
          end
          listed + transcription_models + composition_models
        end

        def build_model(model_id : String, slug : String, *, name : String? = nil, description : String? = nil,
                        data : Payload = Payload.new, transcription : Bool = false) : Model
          transcription ||= TRANSCRIPTION_MODELS.has_key?(model_id)

          Model.build(
            id: model_id,
            name: name || model_id,
            provider: slug,
            family: transcription ? "scribe" : "eleven",
            modalities: modalities_for(data, transcription),
            capabilities: capabilities_from(data, transcription),
            pricing: Payload.new,
            metadata: compact(json(description: description))
          )
        end

        def modalities_for(data : Payload, transcription : Bool) : Model::Modalities
          return Model::Modalities.new(input: %w[audio], output: %w[text]) if transcription
          if Support::JSONValue.truthy?(data["can_do_voice_conversion"]?)
            return Model::Modalities.new(input: %w[audio], output: %w[audio])
          end

          Model::Modalities.new(input: %w[text], output: %w[audio])
        end

        def capabilities_from(data : Payload, transcription : Bool) : Array(String)
          capabilities = [] of String
          capabilities << "transcription" if transcription
          capabilities << "speech_generation" if Support::JSONValue.truthy?(data["can_do_text_to_speech"]?)
          capabilities << "fine_tuning" if Support::JSONValue.truthy?(data["can_be_finetuned"]?)
          capabilities
        end
      end
    end
  end
end
