# ported from lib/ruby_llm/providers/azure/models.rb @ ruby_llm 2.3.0
require "json"

module CrystalLLM
  module Providers
    class Azure < Provider
      # Models methods of the Azure AI Foundry API integration
      module Models
        def models_url : String
          azure_endpoint(:models)
        end

        # Azure reports the same id once per region it is offered in, and keeps
        # returning models whose inference deprecation date has passed. The
        # listing leaves out Azure AI Speech, so fast transcription is
        # appended.
        def parse_list_models_response(response : Transport::Response, slug : String) : Array(Model)
          json_list(Support::JSONValue.dig?(response.body, "data"))
            .uniq { |model_data| Support::JSONValue.dig?(model_data, "id") }
            .reject { |model_data| azure_inference_retired?(model_data) }
            .map { |model_data| azure_model(model_data, slug) } + [fast_transcription_model(slug)]
        end

        private def fast_transcription_model(slug : String) : Model
          Model.build(
            id: Providers::Azure::FAST_TRANSCRIPTION_MODEL,
            name: "Fast Transcription",
            provider: slug,
            family: "azure-speech",
            modalities: Model::Modalities.new(input: %w[audio], output: %w[text]),
            capabilities: %w[transcription],
            pricing: {} of String => JSON::Any
          )
        end

        private def azure_inference_retired?(model_data : JSON::Any) : Bool
          retires_at = Support::JSONValue.dig?(model_data, "deprecation", "inference").try(&.raw)
          case retires_at
          when Int64   then Time.unix(retires_at) < Time.utc
          when Float64 then Time.unix_ms((retires_at * 1000).to_i64) < Time.utc
          else              false
          end
        end

        private def azure_model(model_data : JSON::Any, slug : String) : Model
          id = Support::JSONValue.string?(Support::JSONValue.dig?(model_data, "id")).to_s
          created_at = Support::JSONValue.integer?(Support::JSONValue.dig?(model_data, "created_at"))
          capabilities = Support::JSONValue.dig?(model_data, "capabilities").try(&.as_h?) || {} of String => JSON::Any

          Model.build(
            id: id,
            name: id,
            provider: slug,
            created_at: created_at ? Time.unix(created_at) : nil,
            modalities: azure_modalities(capabilities),
            metadata: compact(json(
              object: Support::JSONValue.dig?(model_data, "object"),
              lifecycle_status: Support::JSONValue.dig?(model_data, "lifecycle_status"),
              inference_retires_at: Support::JSONValue.dig?(model_data, "deprecation", "inference")
            ))
          )
        end

        private def azure_modalities(capabilities : Hash(String, JSON::Any)) : Model::Modalities
          if Support::JSONValue.truthy?(capabilities["embeddings"]?)
            return Model::Modalities.new(input: %w[text], output: %w[embeddings])
          end

          Model::Modalities.new(input: %w[text], output: %w[text])
        end
      end
    end
  end
end
