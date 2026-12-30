# ported from lib/ruby_llm/protocols/gemini/models.rb @ ruby_llm 2.3.0
require "json"

module CrystalLLM
  module Protocols
    class Gemini < Protocol
      # Models methods for the Gemini API integration.
      module Models
        BATCH_METHODS = %w[batchGenerateContent asyncBatchEmbedContent]

        def list_models : Array(Model)
          models = [] of Model
          page_token = nil

          loop do
            token = page_token
            response = @connection.get(models_url) do |request|
              request.params["pageSize"] = "1000"
              request.params["pageToken"] = token if token
            end

            models.concat(parse_list_models_response(response, @provider.slug))
            page_token = Support::JSONValue.string?(truthy_value(dig(response.body, "nextPageToken")))
            break unless page_token
          end

          models
        end

        def models_url : String
          "models"
        end

        def parse_list_models_response(response : Transport::Response, slug : String) : Array(Model)
          json_list(dig(response.body, "models")).map do |model_data|
            model_id = Support::JSONValue.string?(dig(model_data, "name")).to_s.gsub("models/", "")
            methods = Support::JSONValue.strings(dig(model_data, "supportedGenerationMethods"))

            Model.build(
              id: model_id,
              name: Support::JSONValue.string?(truthy_value(dig(model_data, "displayName"))) || model_id,
              provider: slug,
              created_at: nil,
              context_window: Support::JSONValue.integer?(dig(model_data, "inputTokenLimit")),
              max_output_tokens: Support::JSONValue.integer?(dig(model_data, "outputTokenLimit")),
              modalities: modalities_from(methods),
              capabilities: capabilities_from(methods),
              metadata: json(
                version: dig(model_data, "version"),
                description: dig(model_data, "description"),
                supported_generation_methods: methods
              )
            )
          end
        end

        private def modalities_from(methods : Array(String)) : Model::Modalities?
          return unless methods.includes?("embedContent")

          Model::Modalities.new(json(input: ["text"], output: ["embeddings"]))
        end

        private def capabilities_from(methods : Array(String)) : Array(String)
          capabilities = [] of String
          capabilities << "batch" if methods.any? { |method| BATCH_METHODS.includes?(method) }
          capabilities << "caching" if methods.includes?("createCachedContent")
          capabilities.push("streaming", "realtime") if methods.includes?("bidiGenerateContent")
          capabilities
        end
      end
    end
  end
end
