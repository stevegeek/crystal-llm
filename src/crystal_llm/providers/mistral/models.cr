# ported from lib/ruby_llm/providers/mistral/models.rb @ ruby_llm 2.3.0
require "json"

module CrystalLLM
  module Providers
    class Mistral < Provider
      # Model information for Mistral
      module Models
        # Mistral's capability flags, named as Models::Schema::CAPABILITIES names.
        CAPABILITY_FLAGS = {
          "function_calling"             => "function_calling",
          "reasoning"                    => "reasoning",
          "fine_tuning"                  => "fine_tuning",
          "vision"                       => "vision",
          "ocr"                          => "vision",
          "moderation"                   => "moderation",
          "audio_transcription"          => "transcription",
          "audio_transcription_realtime" => "realtime",
          "audio_speech"                 => "speech_generation",
        }

        EMBEDDING_NAME = /(?:\A|[-_ ])embed(?:ding)?(?:\z|[-_ ])/i

        def self.models_dev_alias(model_id : String, models_dev_by_key : Hash(String, Model),
                                  provider_model : Model? = nil) : Model?
          aliases = Support::JSONValue.strings(provider_model.try(&.metadata["aliases"]?))
          source = aliases.compact_map { |alias_id| models_dev_by_key["mistral:#{alias_id}"]? }.first?
          Model.new(source.to_h.merge({"id" => JSON::Any.new(model_id)})) if source
        end

        def models_url : String
          "models"
        end

        def parse_list_models_response(response : Transport::Response, slug : String) : Array(Model)
          json_list(Support::JSONValue.dig?(response.body, "data")).map do |entry|
            model_data = entry.as_h? || {} of String => JSON::Any
            model_id = Support::JSONValue.string?(model_data["id"]?).to_s
            flags = model_data["capabilities"]?.try(&.as_h?) || {} of String => JSON::Any

            Model.build(
              id: model_id,
              name: model_id,
              provider: slug,
              context_window: Support::JSONValue.integer?(model_data["max_context_length"]?),
              modalities: modalities_from(flags, model_data),
              capabilities: capabilities_from(flags),
              metadata: metadata_from(model_data)
            )
          end
        end

        private def capabilities_from(flags : Hash(String, JSON::Any)) : Array(String)
          CAPABILITY_FLAGS.compact_map { |flag, capability| capability if Support::JSONValue.truthy?(flags[flag]?) }
        end

        private def modalities_from(flags : Hash(String, JSON::Any),
                                    model_data : Hash(String, JSON::Any)) : Model::Modalities
          return Model::Modalities.new(input: %w[text], output: %w[embeddings]) if embedding_model?(model_data)
          if Support::JSONValue.truthy?(flags["audio_transcription"]?)
            return Model::Modalities.new(input: %w[audio], output: %w[text])
          end

          input = ["text"]
          input << "image" if Support::JSONValue.truthy?(flags["vision"]?) || Support::JSONValue.truthy?(flags["ocr"]?)
          output = ["text"]
          output << "audio" if Support::JSONValue.truthy?(flags["audio_speech"]?)
          Model::Modalities.new(input: input, output: output)
        end

        private def embedding_model?(model_data : Hash(String, JSON::Any)) : Bool
          values = [model_data["id"]?, model_data["description"]?] + json_list(model_data["aliases"]?)
          values.any? { |value| Support::JSONValue.string?(value).to_s.matches?(EMBEDDING_NAME) }
        end

        private def metadata_from(model_data : Hash(String, JSON::Any)) : Hash(String, JSON::Any)
          metadata = {} of String => JSON::Any
          %w[object owned_by description aliases deprecation deprecation_replacement_model].each do |key|
            value = model_data[key]?
            next if value.nil?

            raw = value.raw
            next if raw.nil? || ((raw.is_a?(String) || raw.is_a?(Array) || raw.is_a?(Hash)) && raw.empty?)

            metadata[key] = value
          end
          metadata
        end
      end
    end
  end
end
