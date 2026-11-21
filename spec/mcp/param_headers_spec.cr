# ported from spec/ruby_llm/mcp/param_headers_spec.rb @ ruby_llm 2.2.3
require "../spec_helper"

private def json(value) : JSON::Any
  JSON.parse(value.to_json)
end

private def tool(properties) : Hash(String, JSON::Any)
  json({"name" => "query", "inputSchema" => {"type" => "object", "properties" => properties}}).as_h
end

private def nested_tool(properties) : Hash(String, JSON::Any)
  tool({"routing" => {"type" => "object", "properties" => properties}})
end

private def region : Hash(String, JSON::Any)
  json({"type" => "string", "x-mcp-header" => "Region"}).as_h
end

private def with_values(schema : Hash(String, JSON::Any), **values) : Hash(String, JSON::Any)
  schema.merge(json(values).as_h)
end

private def arguments(text : String) : Hash(String, JSON::Any)
  JSON.parse(text).as_h
end

private def schema_of(definition : Hash(String, JSON::Any)) : Hash(String, JSON::Any)
  definition["inputSchema"].as_h
end

private def properties_of(definition : Hash(String, JSON::Any)) : Hash(String, JSON::Any)
  schema_of(definition)["properties"].as_h
end

private def headers_for(definition, text : String = "{}") : Hash(String, String)
  CrystalLLM::MCP::ParamHeaders.for(definition, arguments(text))
end

private def valid?(definition) : Bool
  CrystalLLM::MCP::ParamHeaders.valid?(definition)
end

describe CrystalLLM::MCP::ParamHeaders do
  it "mirrors marked arguments that have values" do
    definition = tool({"region"  => {"type" => "string", "x-mcp-header" => "Region"},
                       "verbose" => {"type" => "boolean", "x-mcp-header" => "Verbose"},
                       "limit"   => {"type" => "integer", "x-mcp-header" => "Limit"},
                       "query"   => {"type" => "string"}})

    headers_for(definition, %({"region": "us-west1", "verbose": false, "query": "SELECT 1"}))
      .should eq({"Region" => "us-west1", "Verbose" => "false"})
  end

  it "rejects tools with invalid declarations" do
    valid?(tool({"a" => {"type" => "string", "x-mcp-header" => "Region"}})).should be_true
    valid?(tool({"a" => {"type" => "number", "x-mcp-header" => "Price"}})).should be_false
    valid?(tool({"a" => {"type" => "string", "x-mcp-header" => "Bad Name"}})).should be_false
    valid?(tool({"a" => {"type" => "string", "x-mcp-header" => "Region"},
                 "b" => {"type" => "string", "x-mcp-header" => "region"}})).should be_false
  end

  describe "nested properties" do
    it "mirrors values from their exact property paths" do
      definition = nested_tool({"region" => region})

      headers_for(definition, %({"region": "wrong", "routing": {"region": "us-west1"}}))
        .should eq({"Region" => "us-west1"})
    end

    it "mirrors several levels of properties alongside root arguments" do
      definition = tool({
        "region"  => region,
        "routing" => {"properties" => {
          "account" => {"properties" => {
            "id" => {"type" => "string", "x-mcp-header" => "Account"},
          }},
        }},
      })

      headers_for(definition, %({"region": "us-west1", "routing": {"account": {"id": "account-1"}}}))
        .should eq({"Region" => "us-west1", "Account" => "account-1"})
    end

    it "keeps false and zero nested values" do
      definition = nested_tool({
        "verbose" => {"type" => "boolean", "x-mcp-header" => "Verbose"},
        "limit"   => {"type" => "integer", "x-mcp-header" => "Limit"},
      })

      headers_for(definition, %({"routing": {"verbose": false, "limit": 0}}))
        .should eq({"Verbose" => "false", "Limit" => "0"})
    end

    [%({}), %({"routing": null}), %({"routing": {}}), %({"routing": {"region": null}})].each do |given|
      it "omits a nested header when its path has no value in #{given}" do
        headers_for(nested_tool({"region" => region}), given).should eq({} of String => String)
      end
    end

    it "keeps root headers when a nested object is absent" do
      definition = nested_tool({"region" => region})
      properties_of(definition)["limit"] = json({"type" => "integer", "x-mcp-header" => "Limit"})

      headers_for(definition, %({"limit": 0})).should eq({"Limit" => "0"})
    end

    it "does not substitute defaults for missing arguments" do
      definition = nested_tool({"region" => with_values(region, default: "us-west1")})

      headers_for(definition, %({"routing": {}})).should eq({} of String => String)
    end

    it "preserves an empty nested string value" do
      headers_for(nested_tool({"region" => region}), %({"routing": {"region": ""}})).should eq({"Region" => ""})
    end

    it "preserves safe integer boundary values" do
      definition = nested_tool({"limit" => {"type" => "integer", "x-mcp-header" => "Limit"}})
      maximum = (2_i64 ** 53) - 1

      [-maximum, maximum].each do |value|
        headers_for(definition, %({"routing": {"limit": #{value}}})).should eq({"Limit" => value.to_s})
      end
    end

    it "accepts valid nested declarations without changing the schema" do
      definition = nested_tool({"region" => region})
      original = definition.to_json

      valid?(definition).should be_true
      headers_for(definition, %({"routing": {"region": "us-west1"}}))
      definition.to_json.should eq(original)
    end

    ["", nil, 42, "Bad Name", "Region\r\nInjected"].each do |header|
      it "rejects a nested declaration with header #{header.inspect}" do
        definition = nested_tool({"region" => region.merge({"x-mcp-header" => json(header)})})

        valid?(definition).should be_false
      end
    end

    %w[number object array].each do |type|
      it "rejects a nested declaration of type #{type}" do
        valid?(nested_tool({"region" => with_values(region, type: type)})).should be_false
      end
    end

    it "rejects case-insensitive header duplicates between root and nested properties" do
      definition = nested_tool({"region" => with_values(region, "x-mcp-header": "region")})
      properties_of(definition)["region"] = JSON::Any.new(region)

      valid?(definition).should be_false
    end

    it "rejects case-insensitive header duplicates in separate nested objects" do
      definition = nested_tool({"region" => region})
      properties_of(definition)["other"] = json({
        "properties" => {"region" => with_values(region, "x-mcp-header": "REGION")},
      })

      valid?(definition).should be_false
    end
  end

  describe "statically reachable declarations" do
    it "rejects an annotation on the schema root" do
      definition = tool({} of String => String)
      schema_of(definition)["x-mcp-header"] = JSON::Any.new("Root")

      valid?(definition).should be_false
    end

    %w[items additionalItems contains additionalProperties unevaluatedItems unevaluatedProperties propertyNames
      not if then else contentSchema].each do |keyword|
      it "rejects an annotation under #{keyword}" do
        valid?(tool({"routing" => {keyword => region}})).should be_false
      end
    end

    %w[allOf anyOf oneOf prefixItems].each do |keyword|
      it "rejects an annotation in the #{keyword} schema array" do
        valid?(tool({"routing" => {keyword => [region]}})).should be_false
      end
    end

    %w[$defs definitions patternProperties dependentSchemas dependencies].each do |keyword|
      it "rejects an annotation under the #{keyword} schema map" do
        definition = tool({} of String => String)
        schema_of(definition)[keyword] = json({"entry" => region})

        valid?(definition).should be_false
      end
    end

    it "rejects properties reached through an array schema" do
      item = {"type" => "object", "properties" => {"region" => region}}
      definition = tool({"routes" => {"type" => "array", "items" => item}})

      valid?(definition).should be_false
    end

    it "rejects properties reached through a composition schema" do
      branch = {"type" => "object", "properties" => {"region" => region}}
      definition = tool({"routing" => {"anyOf" => [branch]}})

      valid?(definition).should be_false
    end

    it "rejects an annotation in a referenced definition" do
      definition = tool({"routing" => {"$ref" => "#/$defs/routing"}})
      schema_of(definition)["$defs"] = json({
        "routing" => {"type" => "object", "properties" => {"region" => region}},
      })

      valid?(definition).should be_false
    end

    it "accepts schemas without annotations under composition and array keywords" do
      item = {"anyOf" => [{"type" => "string"}, {"type" => "null"}]}
      definition = tool({"routes" => {"type" => "array", "items" => item}})

      valid?(definition).should be_true
      headers_for(definition, %({"routes": ["us-west1"]})).should eq({} of String => String)
    end

    %w[default const enum examples].each do |keyword|
      it "does not mistake #{keyword} data for a schema declaration" do
        data = {"x-mcp-header" => "Bad Name"}
        value = %w[enum examples].includes?(keyword) ? json([data]) : json(data)
        definition = tool({"routing" => {keyword => value}})

        valid?(definition).should be_true
        headers_for(definition).should eq({} of String => String)
      end
    end

    it "does not mistake a property named x-mcp-header for an annotation" do
      definition = tool({"x-mcp-header" => {"type" => "string"}})

      valid?(definition).should be_true
      headers_for(definition, %({"x-mcp-header": "Bad Name"})).should eq({} of String => String)
    end

    it "accepts boolean schemas without declarations" do
      definition = tool({"enabled" => true, "disabled" => false})

      valid?(definition).should be_true
      headers_for(definition).should eq({} of String => String)
    end
  end
end
