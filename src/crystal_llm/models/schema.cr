# ported from lib/ruby_llm/models/schema.rb @ ruby_llm 2.3.0
require "json"

module CrystalLLM
  class Models
    # Validation schema for entries in the model registry. The spec suite
    # validates the bundled models.json against it.
    #
    # Divergence: ruby_llm declares the schema with the schematist gem's DSL
    # and asks it for the JSON Schema document. This shard has no such DSL
    # dependency, so the same Draft 2020-12 document is built directly.
    #
    # :nodoc:
    module Schema
      CAPABILITIES = %w[
        streaming function_calling tool_choice parallel_tool_calls
        structured_output predicted_outputs
        distillation fine_tuning batch realtime image_generation
        speech_generation transcription translation citations reasoning
        caching moderation json_mode vision video ocr judgment
      ]

      # The Draft 2020-12 JSON Schema document for one model entry. Wrap it in
      # an array schema to validate a whole registry.
      def self.json_schema : JSON::Any
        JSON.parse(document.to_json)
      end

      private def self.document
        {
          "type"        => "object",
          "description" => "A model entry in the CrystalLLM model registry",
          "properties"  => {
            "id"                => {"type" => "string", "description" => "Unique identifier for the model"},
            "name"              => {"type" => "string", "description" => "Display name of the model"},
            "provider"          => {"type" => "string", "description" => "Provider of the model (e.g., openai, anthropic, mistral)"},
            "family"            => nullable({"type" => "string"}, "Model family (e.g., gpt-4, claude-3)"),
            "created_at"        => nullable({"type" => "string"}, "Creation date of the model"),
            "context_window"    => nullable({"type" => "integer", "minimum" => 0}, "Maximum context window size"),
            "max_output_tokens" => nullable({"type" => "integer", "minimum" => 0}, "Maximum output tokens"),
            "knowledge_cutoff"  => nullable({"type" => "string", "format" => "date"}, "Knowledge cutoff date"),
            "modalities"        => {
              "type"       => "object",
              "properties" => {
                "input" => {
                  "type"        => "array",
                  "description" => "Supported input modalities",
                  "items"       => {"type" => "string", "enum" => Models::MODELS_DEV_INPUT_MODALITIES},
                },
                "output" => {
                  "type"        => "array",
                  "description" => "Supported output modalities",
                  "items"       => {"type" => "string", "enum" => Models::MODELS_DEV_OUTPUT_MODALITIES},
                },
              },
              "required"             => %w[input output],
              "additionalProperties" => false,
            },
            "capabilities" => {
              "type"        => "array",
              "description" => "Model capabilities",
              "items"       => {"type" => "string", "enum" => CAPABILITIES},
            },
            "pricing"  => pricing,
            "metadata" => {
              "type"                 => "object",
              "description"          => "Additional metadata about the model",
              "additionalProperties" => true,
            },
            "unlisted_at" => nullable({"type" => "string"}, "When the provider stopped listing the model"),
          },
          "required"             => %w[id name provider context_window max_output_tokens],
          "additionalProperties" => false,
        }
      end

      private def self.nullable(schema, description : String)
        {"description" => description, "anyOf" => [schema, {"type" => "null"}]}
      end

      private def self.pricing
        tier = {
          "type"                 => "object",
          "properties"           => Model::PricingTier::ATTRIBUTES.to_h { |attribute| {attribute, {"type" => "number", "minimum" => 0}} },
          "additionalProperties" => false,
        }
        tiers = Model::PricingCategory::TIERS.to_h { |name| {name, JSON.parse(tier.to_json)} }
        tiers["long_context_threshold"] = JSON.parse({
          "type"        => "integer",
          "minimum"     => 0,
          "description" => "Prompt size above which long_context rates apply",
        }.to_json)
        category = {"type" => "object", "properties" => tiers, "additionalProperties" => false}
        {
          "type"                 => "object",
          "description"          => "Pricing information for the model",
          "properties"           => Model::Pricing::CATEGORIES.to_h { |name| {name, category} },
          "additionalProperties" => false,
        }
      end
    end
  end
end
