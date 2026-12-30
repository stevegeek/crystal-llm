# ported from spec/ruby_llm/models_json_validation_spec.rb @ ruby_llm 2.3.0.

require "./spec_helper"
require "./protocols/cohere_helper"

# A validator for the JSON Schema keywords the registry schema uses.
private def schema_errors(schema : JSON::Any, data : JSON::Any, pointer : String, errors : Array(String)) : Nil
  if alternatives = schema["anyOf"]?
    matches = alternatives.as_a.any? do |alternative|
      attempt = [] of String
      schema_errors(alternative, data, pointer, attempt)
      attempt.empty?
    end
    errors << "#{pointer}: matches none of anyOf" unless matches
    return
  end

  if type = schema["type"]?.try(&.as_s)
    raw = data.raw
    valid = case type
            when "object"  then raw.is_a?(Hash)
            when "array"   then raw.is_a?(Array)
            when "string"  then raw.is_a?(String)
            when "integer" then raw.is_a?(Int64)
            when "number"  then raw.is_a?(Int64) || raw.is_a?(Float64)
            when "null"    then raw.nil?
            else                false
            end
    unless valid
      errors << "#{pointer}: is not of type #{type}"
      return
    end
  end

  if allowed = schema["enum"]?
    errors << "#{pointer}: #{data.to_json} is not one of the allowed values" unless allowed.as_a.includes?(data)
  end
  if minimum = schema["minimum"]?
    number = data.as_f? || 0.0
    errors << "#{pointer}: is below #{minimum}" if number < (minimum.as_f? || 0.0)
  end
  if schema["format"]?.try(&.as_s) == "date"
    errors << "#{pointer}: is not a date" unless data.as_s.matches?(/\A\d{4}-\d{2}-\d{2}\z/)
  end
  if items = schema["items"]?
    data.as_a.each_with_index { |item, index| schema_errors(items, item, "#{pointer}/#{index}", errors) }
  end
  if object = data.as_h?
    properties = schema["properties"]?.try(&.as_h) || {} of String => JSON::Any
    (schema["required"]?.try(&.as_a) || [] of JSON::Any).each do |name|
      errors << "#{pointer}: is missing #{name}" unless object.has_key?(name.as_s)
    end
    object.each do |key, value|
      if property = properties[key]?
        schema_errors(property, value, "#{pointer}/#{key}", errors)
      elsif schema["additionalProperties"]?.try(&.raw) == false
        errors << "#{pointer}: has unexpected property #{key}"
      end
    end
  end
end

describe CrystalLLM::Models do
  models_data = JSON.parse(CrystalLLM::Models::MODELS_JSON)

  it "bundles the models.json next to the source" do
    File.read(CrystalLLM::Models.bundled_registry_file).should eq(CrystalLLM::Models::MODELS_JSON)
  end

  it "validates that models.json conforms to the schema" do
    registry_schema = JSON.parse({
      "$schema" => JSON::Any.new("https://json-schema.org/draft/2020-12/schema"),
      "type"    => JSON::Any.new("array"),
      "items"   => CrystalLLM::Models::Schema.json_schema,
    }.to_json)
    errors = [] of String
    schema_errors(registry_schema, models_data, "", errors)

    errors.first(20).should be_empty
  end

  it "catches entries that do not conform" do
    schema = CrystalLLM::Models::Schema.json_schema
    errors = [] of String
    schema_errors(schema, JSON.parse(%({"id": "m", "name": 1, "provider": "p", "context_window": -1,
      "max_output_tokens": null, "capabilities": ["telepathy"], "knowledge_cutoff": "soon", "extra": true,
      "pricing": {"text_tokens": {"standard": {"input_per_million": -1, "bogus": 1}}}})), "", errors)

    errors.should eq([
      "/name: is not of type string",
      "/context_window: matches none of anyOf",
      "/capabilities/0: \"telepathy\" is not one of the allowed values",
      "/knowledge_cutoff: matches none of anyOf",
      ": has unexpected property extra",
      "/pricing/text_tokens/standard/input_per_million: is below 0",
      "/pricing/text_tokens/standard: has unexpected property bogus",
    ])
  end

  # From spec/ruby_llm/protocols/cohere/models_spec.rb.
  it "accepts the OCR metadata the Cohere catalog produces" do
    body = %({"models": [{"name": "parse-v5.0", "endpoints": ["parse"]}]})
    models = CohereSpec.protocol(nil).parse_list_models_response(CohereSpec.response(JSON.parse(body)), "cohere")
    written = JSON.parse(CrystalLLM::Models::Registry.pretty_json(models))
    errors = [] of String
    schema_errors(CrystalLLM::Models::Schema.json_schema, written[0], "", errors)

    written[0]["capabilities"].should eq(JSON.parse(%(["ocr"])))
    errors.should be_empty
  end

  it "validates that all capabilities are arrays" do
    models_data.as_a.reject { |model| model["capabilities"]?.nil? || model["capabilities"].as_a? }.should be_empty
  end

  it "lists Vertex AI models by their actual name, never a version-pinned id" do
    ids = models_data.as_a.select { |model| model["provider"] == "vertexai" }.map(&.["id"].as_s)

    ids.should_not be_empty
    ids.select(&.includes?('@')).should be_empty
  end

  it "loads every bundled entry" do
    models = CrystalLLM::Models.models_from_bundle
    models.size.should eq(models_data.as_a.size)
    models.size.should be > 1000
  end

  it "writes every bundled entry back out as it was read" do
    written = JSON.parse(CrystalLLM::Models::Registry.pretty_json(CrystalLLM::Models.models_from_bundle))
    written.as_a.zip(models_data.as_a).each do |ours, theirs|
      ours.should eq(theirs)
    end
  end
end
