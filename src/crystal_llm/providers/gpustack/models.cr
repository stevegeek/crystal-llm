# ported from lib/ruby_llm/providers/gpustack/models.rb @ ruby_llm 2.3.0
require "json"

module CrystalLLM
  module Providers
    class GPUStack < Provider
      # Models methods of the GPUStack API integration. GPUStack 2.x serves
      # the plain OpenAI list format at /v1/models; categories arrive through
      # per-category queries because the list response doesn't include them.
      module Models
        CATEGORIES = %w[llm embedding image reranker speech_to_text text_to_speech unknown]

        def models_url : String
          "models?with_meta=true"
        end

        def list_models : Array(Model)
          models = {} of String => Hash(String, JSON::Any)
          categories = {} of String => Array(String)
          CATEGORIES.each do |category|
            listed_models(@connection.get("#{models_url}&categories=#{category}")).each do |model|
              id = Support::JSONValue.string?(model["id"]?).to_s
              models[id] ||= model
              (categories[id] ||= [] of String) << category
            end
          end
          models.map do |id, model|
            build_model(model.merge({"categories" => Support::JSONValue.from(categories[id])}), @provider.slug)
          end
        end

        def parse_list_models_response(response : Transport::Response, slug : String) : Array(Model)
          listed_models(response).map { |model| build_model(model, slug) }
        end

        private def listed_models(response : Transport::Response) : Array(Hash(String, JSON::Any))
          data = Support::JSONValue.dig?(response.body, "data").try(&.as_a?) || [] of JSON::Any
          data.compact_map(&.as_h?)
        end

        private def build_model(model : Hash(String, JSON::Any), slug : String) : Model
          meta = model["meta"]?.try(&.as_h?) || {} of String => JSON::Any
          categories = Support::JSONValue.strings(model["categories"]?)
          id = Support::JSONValue.string?(model["id"]?).to_s
          created = Support::JSONValue.integer?(model["created"]?)

          Model.build(
            id: id,
            name: id,
            created_at: created ? Time.unix(created) : nil,
            provider: slug,
            family: "gpustack",
            context_window: context_window(meta),
            max_output_tokens: context_window(meta),
            capabilities: build_capabilities(categories, meta),
            modalities: build_modalities(categories, meta),
            pricing: {} of String => JSON::Any,
            metadata: {
              "owned_by"   => model["owned_by"]? || JSON::Any.new(nil),
              "categories" => Support::JSONValue.from(categories),
              "meta"       => model["meta"]? || JSON::Any.new(nil),
            }
          )
        end

        private def context_window(meta : Hash(String, JSON::Any)) : Int64?
          Support::JSONValue.integer?(Support::JSONValue.presence(meta["n_ctx"]?) || meta["max_model_len"]?)
        end

        private def build_capabilities(categories : Array(String), meta : Hash(String, JSON::Any)) : Array(String)
          return [] of String unless categories.includes?("llm")

          capabilities = %w[streaming structured_output json_mode]
          capabilities << "function_calling" if Support::JSONValue.truthy?(meta["support_tool_calls"]?)
          capabilities << "vision" if Support::JSONValue.truthy?(meta["support_vision"]?)
          capabilities << "reasoning" if Support::JSONValue.truthy?(meta["support_reasoning"]?)
          capabilities
        end

        private def build_modalities(categories : Array(String), meta : Hash(String, JSON::Any)) : Model::Modalities
          Model::Modalities.new(input: input_modalities(categories, meta), output: output_modalities(categories))
        end

        private def input_modalities(categories : Array(String), meta : Hash(String, JSON::Any)) : Array(String)
          inputs = [] of String
          inputs << "text" unless (categories & %w[llm embedding image reranker text_to_speech]).empty?
          inputs << "image" if categories.includes?("llm") && Support::JSONValue.truthy?(meta["support_vision"]?)
          inputs << "audio" if audio_input?(categories, meta)
          inputs
        end

        private def audio_input?(categories : Array(String), meta : Hash(String, JSON::Any)) : Bool
          categories.includes?("speech_to_text") ||
            (categories.includes?("llm") && Support::JSONValue.truthy?(meta["support_audio"]?))
        end

        private def output_modalities(categories : Array(String)) : Array(String)
          outputs = [] of String
          outputs << "text" unless (categories & %w[llm speech_to_text reranker]).empty?
          outputs << "embeddings" if categories.includes?("embedding")
          outputs << "image" if categories.includes?("image")
          outputs << "audio" if categories.includes?("text_to_speech")
          outputs
        end
      end
    end
  end
end
