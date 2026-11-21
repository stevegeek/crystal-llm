# ported from lib/ruby_llm/providers/openai/models.rb @ ruby_llm 2.2.3
require "json"

module CrystalLLM
  module Providers
    class OpenAI < Provider
      # Provider-owned model catalog reconciliation.
      module Models
        SNAPSHOT_BASES = {
          "gpt-3.5-turbo-0125"     => "gpt-3.5-turbo",
          "gpt-3.5-turbo-1106"     => "gpt-3.5-turbo",
          "gpt-4-0314"             => "gpt-4",
          "gpt-4-0613"             => "gpt-4",
          "gpt-4-turbo-2024-04-09" => "gpt-4-turbo",
          "o1-2024-12-17"          => "o1",
          "o3-mini-2025-01-31"     => "o3-mini",
        }

        def self.models_dev_alias(model_id : String, models_dev_by_key : Hash(String, Model),
                                  provider_model : Model? = nil) : Model?
          if base_id = SNAPSHOT_BASES[model_id]?
            source = models_dev_by_key["openai:#{base_id}"]?
            return snapshot_of(source, model_id) if source
          end

          match = model_id.match(/\A(.+)-(\d{4}-\d{2}-\d{2})\z/)
          return unless match

          source = models_dev_by_key["openai:#{match[1]}"]?
          created_at = source.try(&.created_at)
          return unless source && created_at
          return unless created_at.to_s("%Y-%m-%d") == match[2]

          snapshot_of(source, model_id)
        end

        private def self.snapshot_of(source : Model, model_id : String) : Model
          Model.new(source.to_h.merge({"id" => JSON::Any.new(model_id)}))
        end
      end
    end
  end
end
