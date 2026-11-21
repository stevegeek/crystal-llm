# ported from lib/ruby_llm/protocols/cohere/models.rb @ ruby_llm 2.2.3
require "json"

module CrystalLLM
  module Protocols
    class Cohere < Protocol
      # Model information for the Cohere API.
      module Models
        FEATURE_CAPABILITIES = {
          "tools"       => "function_calling",
          "tool_choice" => "tool_choice",
          "json_schema" => "structured_output",
          "json_mode"   => "json_mode",
          "citations"   => "citations",
        }

        # The model catalog is the one endpoint Cohere still serves from v1.
        def models_url : String
          "v1/models?page_size=1000"
        end

        def parse_list_models_response(response : Transport::Response, slug : String) : Array(Model)
          listed = json_list(Support::JSONValue.dig?(response.body, "models"))
          listed.reject { |model| truthy_value(Support::JSONValue.dig?(model, "is_deprecated")) }.map do |model_data|
            fields = model_data.as_h? || Payload.new
            model_id = Support::JSONValue.string?(fields["name"]?).to_s
            endpoints = Support::JSONValue.strings(fields["endpoints"]?)

            Model.build(
              id: model_id,
              name: model_id,
              provider: slug,
              context_window: model_context_window(fields["context_length"]?),
              modalities: modalities_from(endpoints),
              capabilities: capabilities_from(endpoints, fields["features"]?),
              metadata: compact(json(
                endpoints: endpoints,
                default_endpoints: json_list(fields["default_endpoints"]?),
                features: json_list(fields["features"]?),
                finetuned: fields["finetuned"]?,
                tokenizer_url: fields["tokenizer_url"]?
              ))
            )
          end
        end

        # Ruby's `to_i` of a context length Cohere sends as a number.
        private def model_context_window(value : JSON::Any?) : Int64?
          case raw = value.try(&.raw)
          when Int64   then raw
          when Float64 then raw.to_i64
          when String  then raw.to_i64? || 0_i64
          end
        end

        def modalities_from(endpoints : Array(String)) : Model::Modalities
          return Model::Modalities.new(input: %w[image], output: %w[text]) if endpoints.includes?("parse")
          return Model::Modalities.new(input: %w[audio], output: %w[text]) if transcription_endpoint?(endpoints)

          return embedding_modalities(endpoints) if embedding_endpoint?(endpoints)
          return Model::Modalities.new(input: %w[text], output: %w[rerank]) if rerank_endpoint?(endpoints)

          Model::Modalities.new(input: %w[text], output: %w[text])
        end

        def capabilities_from(endpoints : Array(String), features : JSON::Any?) : Array(String)
          return %w[ocr] if endpoints.includes?("parse")
          return %w[transcription] if transcription_endpoint?(endpoints)
          return [] of String if embedding_endpoint?(endpoints) || rerank_endpoint?(endpoints)

          listed = Support::JSONValue.strings(features)
          capabilities = [] of String
          capabilities << "streaming" if endpoints.any? { |endpoint| %w[chat generate].includes?(endpoint) }
          FEATURE_CAPABILITIES.each do |feature, capability|
            capabilities << capability if listed.includes?(feature)
          end
          capabilities
        end

        private def embedding_endpoint?(endpoints : Array(String)) : Bool
          endpoints.any?(&.starts_with?("embed"))
        end

        private def embedding_modalities(endpoints : Array(String)) : Model::Modalities
          input = [] of String
          input << "text" if endpoints.includes?("embed")
          input << "image" if endpoints.any?(&.starts_with?("embed_image"))
          Model::Modalities.new(input: input.empty? ? %w[text] : input, output: %w[embeddings])
        end

        private def rerank_endpoint?(endpoints : Array(String)) : Bool
          endpoints.any?(&.starts_with?("rerank"))
        end

        private def transcription_endpoint?(endpoints : Array(String)) : Bool
          endpoints.any?(&.starts_with?("transcri"))
        end
      end
    end
  end
end
