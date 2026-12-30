# ported from lib/ruby_llm/providers/perplexity/models.rb @ ruby_llm 2.3.0
require "json"
require "../../protocols/perplexity/agent"

module CrystalLLM
  module Providers
    class Perplexity < Provider
      # Models methods of the Perplexity API integration.
      module Models
        # What CrystalLLM knows of a model the endpoint does not list.
        record StaticModel, context_window : Int64? = nil, input_price : Float64? = nil,
          output_price : Float64? = nil, reasoning_price : Float64? = nil,
          capabilities : Array(String) = [] of String

        SEARCH_MODEL_IDS = %w[
          sonar
          sonar-pro
          sonar-reasoning-pro
          sonar-deep-research
        ]
        PRESET_MODEL_IDS    = Protocols::Perplexity::Agent::PRESETS
        EMBEDDING_MODEL_IDS = %w[
          pplx-embed-v1-0.6b
          pplx-embed-v1-4b
        ]
        DECISION_MODEL_IDS = %w[
          pplx-decider-latest
          pplx-decider-v1.3
          pplx-decider-flash-latest
          pplx-decider-flash-v1.3
          guardian-1-decider
        ]
        STATIC_MODEL_IDS  = SEARCH_MODEL_IDS + PRESET_MODEL_IDS + EMBEDDING_MODEL_IDS + DECISION_MODEL_IDS
        PRESET_MODEL_DATA = PRESET_MODEL_IDS.to_h do |id|
          {id, StaticModel.new(capabilities: %w[streaming structured_output citations function_calling])}
        end
        STATIC_MODEL_DATA = PRESET_MODEL_DATA.merge({
          "sonar" => StaticModel.new(
            context_window: 128_000, input_price: 1.0, output_price: 1.0,
            capabilities: %w[streaming structured_output citations]
          ),
          "sonar-pro" => StaticModel.new(
            context_window: 200_000, input_price: 3.0, output_price: 15.0,
            capabilities: %w[streaming structured_output citations]
          ),
          "sonar-reasoning-pro" => StaticModel.new(
            context_window: 128_000, input_price: 2.0, output_price: 8.0,
            capabilities: %w[streaming structured_output citations reasoning]
          ),
          "sonar-deep-research" => StaticModel.new(
            context_window: 128_000, input_price: 2.0, output_price: 8.0, reasoning_price: 3.0,
            capabilities: %w[streaming structured_output citations reasoning]
          ),
          "pplx-embed-v1-0.6b" => StaticModel.new(context_window: 32_768, input_price: 0.004),
          "pplx-embed-v1-4b"   => StaticModel.new(context_window: 32_768, input_price: 0.03),
        }).merge(DECISION_MODEL_IDS.to_h { |id| {id, StaticModel.new(capabilities: %w[vision judgment])} })

        def models_url : String
          "v1/models"
        end

        def list_models : Array(Model)
          super
        rescue error : Error
          CrystalLLM.logger.warn { "Perplexity models endpoint failed (#{error.message}). Using the static model list." }
          static_models(@provider.slug)
        end

        # The models endpoint lists the multi-model catalog but not the search
        # models, presets, embedding models, or decision models, so those ride
        # along statically.
        def parse_list_models_response(response : Transport::Response, slug : String) : Array(Model)
          listed = json_list(Support::JSONValue.dig?(response.body, "data")).map do |model_data|
            id = Support::JSONValue.string?(Support::JSONValue.dig?(model_data, "id")).to_s
            create_model_info(id, slug, pricing: endpoint_pricing(Support::JSONValue.dig?(model_data, "pricing")))
          end

          static_models(slug, ids: STATIC_MODEL_IDS - listed.map(&.id)) + listed
        end

        def static_models(slug : String, *, ids : Array(String) = STATIC_MODEL_IDS) : Array(Model)
          ids.map { |id| create_model_info(id, slug) }
        end

        def create_model_info(id : String, slug : String, *, pricing : Hash(String, JSON::Any)? = nil) : Model
          static = STATIC_MODEL_DATA.fetch(id) { StaticModel.new }

          Model.build(
            id: id,
            name: id,
            provider: slug,
            context_window: static.context_window,
            capabilities: static.capabilities,
            pricing: pricing || static_pricing(static),
            modalities: modalities_for(id),
            metadata: {} of String => JSON::Any
          )
        end

        def modalities_for(id : String) : Model::Modalities?
          return Model::Modalities.new(input: %w[text], output: %w[embeddings]) if EMBEDDING_MODEL_IDS.includes?(id)

          Model::Modalities.new(input: %w[text image], output: %w[judgment]) if DECISION_MODEL_IDS.includes?(id)
        end

        def endpoint_pricing(pricing : JSON::Any?) : Hash(String, JSON::Any)?
          fields = pricing.try(&.as_h?)
          return nil unless fields

          standard = compact(json(
            input_per_million: fields["input"]?,
            output_per_million: fields["output"]?,
            cache_read_input_per_million: fields["cache_read"]?,
            cache_write_input_per_million: fields["cache_write"]?
          ))
          json(text_tokens: {standard: standard}) unless standard.empty?
        end

        def static_pricing(data : StaticModel) : Hash(String, JSON::Any)
          input_price = data.input_price
          return {} of String => JSON::Any unless input_price

          standard = {"input_per_million" => JSON::Any.new(input_price)}
          data.output_price.try { |price| standard["output_per_million"] = JSON::Any.new(price) }
          data.reasoning_price.try { |price| standard["reasoning_output_per_million"] = JSON::Any.new(price) }
          json(text_tokens: {standard: standard})
        end
      end
    end
  end
end
