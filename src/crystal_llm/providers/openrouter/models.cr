# ported from lib/ruby_llm/providers/openrouter/models.rb @ ruby_llm 2.3.0
require "json"

module CrystalLLM
  module Providers
    class OpenRouter < Provider
      # Models methods of the OpenRouter API integration. Chat models come
      # from the main catalog; embedding, speech, transcription, image, and
      # decision models live in separate catalogs that are merged in.
      module Models
        CATALOG_URLS = [
          "models",
          "embeddings/models",
          "models?output_modalities=speech",
          "models?output_modalities=transcription",
          "models?output_modalities=rerank",
          "models?output_modalities=decisions",
          "images/models",
        ]

        OUTPUT_MODALITY_MAP = {
          "speech"        => "audio",
          "transcription" => "text",
          "decisions"     => "judgment",
        }

        CAPABILITY_BY_OUTPUT_MODALITY = {
          "speech"        => "speech_generation",
          "transcription" => "transcription",
          "image"         => "image_generation",
          "decisions"     => "judgment",
        }

        CAPABILITIES_BY_INPUT_MODALITY = {
          "image" => %w[vision],
          "video" => %w[vision video],
        }

        CAPABILITY_PARAMETERS = {
          "function_calling"    => %w[tools tool_choice],
          "tool_choice"         => %w[tool_choice],
          "parallel_tool_calls" => %w[parallel_tool_calls],
          "structured_output"   => %w[response_format structured_outputs],
          "batch"               => %w[batch],
        }

        PRICING_TYPES = {
          "prompt"             => "input_per_million",
          "completion"         => "output_per_million",
          "input_cache_read"   => "cache_read_input_per_million",
          "input_cache_write"  => "cache_write_input_per_million",
          "internal_reasoning" => "reasoning_output_per_million",
        }

        def list_models : Array(Model)
          CATALOG_URLS.flat_map do |url|
            parse_list_models_response @connection.get(url), @provider.slug
          end.uniq!(&.id)
        end

        def models_url : String
          "models"
        end

        def parse_list_models_response(response : Transport::Response, slug : String) : Array(Model)
          json_list(Support::JSONValue.dig?(response.body, "data")).map do |model_data|
            output_modalities = Support::JSONValue.strings(
              Support::JSONValue.dig?(model_data, "architecture", "output_modalities"))
            input_modalities = Support::JSONValue.strings(
              Support::JSONValue.dig?(model_data, "architecture", "input_modalities"))
            modalities = Model::Modalities.new(
              input: input_modalities,
              output: output_modalities.map { |modality| OUTPUT_MODALITY_MAP.fetch(modality, modality) }.uniq!
            )

            standard = Protocol::Payload.new
            PRICING_TYPES.each do |source_key, target_key|
              value = price(Support::JSONValue.dig?(model_data, "pricing", source_key))
              standard[target_key] = JSON::Any.new(value * 1_000_000) if value.positive?
            end

            supported_parameters = Support::JSONValue.dig?(model_data, "supported_parameters")
            capabilities = supported_parameters_to_capabilities(supported_parameters) |
                           input_modality_capabilities(modalities.input) |
                           output_modalities.compact_map { |modality| CAPABILITY_BY_OUTPUT_MODALITY[modality]? }
            capabilities -= ["streaming"] if output_modalities.includes?("decisions")

            model_id = Support::JSONValue.string?(Support::JSONValue.dig?(model_data, "id")).to_s
            created = Support::JSONValue.integer?(Support::JSONValue.dig?(model_data, "created"))

            Model.build(
              id: model_id,
              name: Support::JSONValue.string?(Support::JSONValue.dig?(model_data, "name")),
              provider: slug,
              family: model_id.split('/').first,
              created_at: created ? Time.unix(created) : nil,
              context_window: Support::JSONValue.integer?(Support::JSONValue.dig?(model_data, "context_length")),
              max_output_tokens: Support::JSONValue.integer?(
                Support::JSONValue.dig?(model_data, "top_provider", "max_completion_tokens")),
              knowledge_cutoff: Support::JSONValue.string?(Support::JSONValue.dig?(model_data, "knowledge_cutoff")),
              modalities: modalities,
              capabilities: capabilities,
              pricing: json(text_tokens: {standard: standard}),
              metadata: json(
                description: Support::JSONValue.dig?(model_data, "description"),
                architecture: Support::JSONValue.dig?(model_data, "architecture"),
                top_provider: Support::JSONValue.dig?(model_data, "top_provider"),
                per_request_limits: Support::JSONValue.dig?(model_data, "per_request_limits"),
                supported_parameters: supported_parameters,
                expiration_date: Support::JSONValue.dig?(model_data, "expiration_date")
              )
            )
          end
        end

        private def input_modality_capabilities(input_modalities : Array(String)) : Array(String)
          input_modalities.flat_map { |modality| CAPABILITIES_BY_INPUT_MODALITY.fetch(modality, [] of String) }.uniq!
        end

        private def supported_parameters_to_capabilities(params : JSON::Any?) : Array(String)
          return [] of String unless Support::JSONValue.truthy?(params)

          names = Support::JSONValue.strings(params)
          ["streaming"] + CAPABILITY_PARAMETERS.compact_map do |capability, parameters|
            capability if parameters.any? { |parameter| names.includes?(parameter) }
          end
        end

        # Ruby's `to_f` of a price, which the catalog sends as text.
        private def price(value : JSON::Any?) : Float64
          case raw = value.try(&.raw)
          when Int64, Float64 then raw.to_f64
          when String         then raw.to_f64? || 0.0
          else                     0.0
          end
        end
      end
    end
  end
end
