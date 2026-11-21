# ported from lib/ruby_llm/providers/xai/models.rb @ ruby_llm 2.2.3
require "json"

module CrystalLLM
  module Providers
    class XAI < Provider
      # Models metadata for xAI list models. The list endpoint omits the
      # TTS and STT services, so those are appended under the grok-tts and
      # grok-stt names from xAI's model catalog.
      module Models
        AUDIO_MODELS = {
          "grok-tts" => {
            name:         "Grok TTS",
            input:        ["text"],
            output:       ["audio"],
            capabilities: [] of String,
          },
          "grok-stt" => {
            name:         "Grok STT",
            input:        ["audio"],
            output:       ["text"],
            capabilities: ["transcription"],
          },
        }

        def parse_list_models_response(response : Transport::Response, slug : String) : Array(Model)
          listed = json_list(Support::JSONValue.dig?(response.body, "data")).map do |model_data|
            model_id = Support::JSONValue.string?(Support::JSONValue.dig?(model_data, "id")).to_s
            created = Support::JSONValue.integer?(Support::JSONValue.dig?(model_data, "created"))

            Model.build(
              id: model_id,
              name: model_id,
              provider: slug,
              created_at: created ? Time.unix(created) : nil,
              metadata: compact(json(
                object: Support::JSONValue.dig?(model_data, "object"),
                owned_by: Support::JSONValue.dig?(model_data, "owned_by")
              ))
            )
          end
          listed + audio_models(slug)
        end

        private def audio_models(slug : String) : Array(Model)
          AUDIO_MODELS.map do |model_id, info|
            Model.build(
              id: model_id,
              name: info[:name],
              provider: slug,
              family: "grok",
              modalities: Model::Modalities.new(input: info[:input], output: info[:output]),
              capabilities: info[:capabilities],
              pricing: Protocol::Payload.new,
              metadata: Protocol::Payload.new
            )
          end
        end
      end
    end
  end
end
