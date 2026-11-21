# ported from lib/ruby_llm/protocols/chat_completions/models.rb @ ruby_llm 2.2.3
require "json"

module CrystalLLM
  module Protocols
    class ChatCompletions < Protocol
      # Models methods of the OpenAI API integration.
      module Models
        def models_url : String
          "models"
        end

        def parse_list_models_response(response : Transport::Response, slug : String) : Array(Model)
          json_list(Support::JSONValue.dig?(response.body, "data")).map do |model_data|
            model_id = Support::JSONValue.string?(Support::JSONValue.dig?(model_data, "id")).to_s
            created = Support::JSONValue.integer?(Support::JSONValue.dig?(model_data, "created"))

            Model.build(
              id: model_id,
              name: model_id,
              provider: slug,
              created_at: created ? Time.unix(created) : nil,
              metadata: model_metadata(model_data.as_h? || {} of String => JSON::Any)
            )
          end
        end

        private def model_metadata(model_data : Hash(String, JSON::Any)) : Hash(String, JSON::Any)
          metadata = json(
            object: model_data["object"]?,
            owned_by: model_data["owned_by"]?
          )
          truthy_value(model_data["shutdown_date"]?).try { |date| metadata["shutdown_date"] = date }
          metadata
        end
      end
    end
  end
end
