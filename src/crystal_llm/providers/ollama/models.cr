# ported from lib/ruby_llm/providers/ollama/models.rb @ ruby_llm 2.3.0
require "json"

module CrystalLLM
  module Providers
    class Ollama < Provider
      # Models methods for the Ollama API integration.
      module Models
        SHOW_URL       = "../api/show"
        CAPABILITY_MAP = {
          "tools"    => "function_calling",
          "vision"   => "vision",
          "thinking" => "reasoning",
        }

        # What `/api/show` reports for each model, by id.
        alias Details = Hash(String, Array(String))

        def models_url : String
          "models"
        end

        def model_capabilities : Array(String)
          %w[streaming structured_output]
        end

        def list_models : Array(Model)
          response = @connection.get models_url
          parse_list_models_response(response, @provider.slug, details: show_models(response))
        end

        def parse_list_models_response(response : Transport::Response, slug : String) : Array(Model)
          parse_list_models_response(response, slug, details: Details.new)
        end

        def parse_list_models_response(response : Transport::Response, slug : String, *,
                                       details : Details) : Array(Model)
          listed_models(response).map do |model|
            id = Support::JSONValue.string?(model["id"]?).to_s
            reported = details[id]? || [] of String
            created = Support::JSONValue.integer?(model["created"]?)
            Model.build(
              id: id,
              name: id,
              provider: slug,
              family: "ollama",
              created_at: created ? Time.unix(created) : nil,
              modalities: build_modalities(reported),
              capabilities: build_capabilities(reported),
              pricing: {} of String => JSON::Any,
              metadata: {"owned_by" => model["owned_by"]? || JSON::Any.new(nil)}
            )
          end
        end

        private def listed_models(response : Transport::Response) : Array(Hash(String, JSON::Any))
          data = Support::JSONValue.dig?(response.body, "data")
          return [] of Hash(String, JSON::Any) if data.nil? || data.raw.nil?

          (data.as_a? || [data]).compact_map(&.as_h?)
        end

        private def show_models(response : Transport::Response) : Details
          details = Details.new
          listed_models(response).each do |model|
            id = model["id"]?.try { |value| Support::JSONValue.string?(value) }
            details[id] = show_model(id) if id
          end
          details
        end

        private def show_model(id : String) : Array(String)
          body = @connection.post(SHOW_URL, {"model" => JSON::Any.new(id)}).body
          Support::JSONValue.strings(Support::JSONValue.dig?(body, "capabilities"))
        rescue error : Error | Transport::HTTPError | IO::Error
          CrystalLLM.logger.debug { "Ollama did not report capabilities for #{id} (#{error.message})." }
          [] of String
        end

        private def build_capabilities(reported : Array(String)) : Array(String)
          return [] of String if reported.includes?("embedding")
          return %w[judgment] if reported.includes?("decision")

          derived = CAPABILITY_MAP.compact_map { |native, capability| capability if reported.includes?(native) }
          model_capabilities + derived
        end

        private def build_modalities(reported : Array(String)) : Model::Modalities
          return Model::Modalities.new(input: %w[text], output: %w[embeddings]) if reported.includes?("embedding")
          return Model::Modalities.new(input: %w[text], output: %w[judgment]) if reported.includes?("decision")

          input = %w[text]
          input << "image" if reported.includes?("vision")
          Model::Modalities.new(input: input, output: %w[text])
        end
      end
    end
  end
end
