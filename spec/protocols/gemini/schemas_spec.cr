# ported from spec/ruby_llm/protocols/gemini/schemas_spec.rb @ ruby_llm 2.3.0.
#
# A schema always has String keys here, so the example about Symbol keys has
# no counterpart. The examples marked as additions cover the branches the
# upstream ones leave out.

require "../../spec_helper"
require "../../support/gemini_provider"

private alias Schemas = CrystalLLM::Protocols::Gemini::Schemas

private def j(value) : JSON::Any
  CrystalLLM::Support::JSONValue.any(value)
end

private def nested(levels : Int32, leaf = {"type" => "string"}) : Hash(String, JSON::Any)
  (1..levels).reduce(j(leaf)) do |schema, _|
    j({"type" => "object", "properties" => {"child" => schema}, "required" => ["child"]})
  end.as_h
end

private def resolve(schema : Hash(String, JSON::Any), node : JSON::Any, key : String = "$defs") : JSON::Any
  reference = node.as_h?.try(&.["$ref"]?)
  return node unless reference

  resolve(schema, schema[key].as_h[reference.as_s.lchop("#/#{key}/")], key)
end

private def depth_of_values(schema : Hash(String, JSON::Any), node : JSON::Any = JSON::Any.new(schema),
                            key : String = "$defs") : Int32
  node = resolve(schema, node, key)
  properties = node.as_h?.try(&.["properties"]?)
  properties ? 1 + depth_of_values(schema, properties["child"], key) : 0
end

describe CrystalLLM::Protocols::Gemini::Schemas do
  describe ".nesting" do
    it "counts objects and arrays" do
      Schemas.nesting(j({"a" => [[{"b" => 1}]]})).should eq(4)
    end
  end

  describe ".render_schema" do
    it "sends a schema as deep as Gemini accepts as it is" do
      schema = nested(15, {"type" => "string", "enum" => ["a"]})

      Schemas.nesting(schema).should eq(Schemas::MAX_DEPTH)
      Schemas.render_schema(schema).should be(schema)
    end

    it "moves the deep subschemas of a deeper schema into $defs" do
      rendered = Schemas.render_schema(nested(20))

      Schemas.nesting(rendered).should eq(17)
      rendered["$defs"].as_h.keys.all?(&.starts_with?("nested")).should be_true
      depth_of_values(rendered).should eq(20)
    end

    it "moves a subschema from the 16th level on" do
      rendered = Schemas.render_schema(nested(7, {"type" => "array", "items" => nested(10)}))

      Schemas.nesting(rendered).should eq(17)
    end

    it "moves the deep subschemas of a deep definition too" do
      schema = j({"type" => "object", "properties" => {"tree" => {"$ref" => "#/$defs/Tree"}},
                  "$defs" => {"Tree" => nested(20)}}).as_h

      Schemas.nesting(Schemas.render_schema(schema)).should be <= Schemas::MAX_DEPTH
    end

    it "keeps boolean subschemas where they are" do
      schema = nested(20, {"type" => "object", "additionalProperties" => false})

      rendered = Schemas.render_schema(schema)

      Schemas.nesting(rendered).should be <= Schemas::MAX_DEPTH
      rendered.to_json.should contain(%("additionalProperties":false))
    end

    it "moves the subschemas of a schema that references other documents" do
      schema = nested(20, {"$ref" => "https://example.com/tag.json"})

      Schemas.nesting(Schemas.render_schema(schema)).should be <= Schemas::MAX_DEPTH
    end

    it "keeps the definitions a schema already has, and their references" do
      leaf = {"type" => "string", "minLength" => 2}
      schema = nested(20, {"$ref" => "#/$defs/Leaf"}).merge({"$defs" => j({"Leaf" => leaf})})

      rendered = Schemas.render_schema(schema)

      rendered["$defs"]["Leaf"].should eq(j({"type" => "string", "minLength" => 2}))
      Schemas.nesting(rendered).should be <= Schemas::MAX_DEPTH
    end

    it "reaches subschemas inside unions and arrays" do
      union = (1..11).reduce(j({"type" => "string"})) do |schema, _|
        j({"anyOf" => [{"type" => "array", "items" => schema}, {"type" => "null"}]})
      end

      rendered = Schemas.render_schema(j({"type" => "object", "properties" => {"tags" => union}}).as_h)

      Schemas.nesting(rendered).should be <= Schemas::MAX_DEPTH
    end

    it "leaves a schema alone when a reference points inside a definition" do
      schema = j({"type" => "object", "properties" => {"leaf" => {"$ref" => "#/$defs/Tree/properties/child"}},
                  "$defs" => {"Tree" => nested(20)}}).as_h

      Schemas.render_schema(schema).should eq(schema)
    end

    it "leaves a schema alone when a subschema starts a resource of its own" do
      schema = nested(20, {"$id" => "https://example.com/leaf.json", "type" => "string"})

      Schemas.render_schema(schema).should eq(schema)
    end

    it "moves the subschemas of a schema that names itself" do
      schema = nested(20).merge({"$id" => j("https://example.com/tree.json")})

      Schemas.nesting(Schemas.render_schema(schema)).should be <= Schemas::MAX_DEPTH
    end

    it "leaves a schema alone when moving its subschemas would break a reference into it" do
      properties = nested(20)["properties"].as_h.merge({"copy" => j({"$ref" => "#/properties/child"})})
      schema = nested(20).merge({"properties" => JSON::Any.new(properties)})

      Schemas.render_schema(schema).should eq(schema)
    end

    # Addition: the schema itself is not changed, so it can be rendered again.
    it "leaves the schema it was given as it was" do
      schema = nested(20)
      before = schema.to_json

      Schemas.render_schema(schema)

      schema.to_json.should eq(before)
    end

    # Addition: a schema written for an older draft keeps its `definitions`.
    it "moves subschemas into definitions when that is where the schema keeps them" do
      leaf = {"type" => "string", "minLength" => 2}
      schema = nested(20, {"$ref" => "#/definitions/Leaf"}).merge({"definitions" => j({"Leaf" => leaf})})

      rendered = Schemas.render_schema(schema)

      rendered.has_key?("$defs").should be_false
      rendered["definitions"]["Leaf"].should eq(j(leaf))
      rendered["definitions"].as_h.keys.should contain("nested1")
      rendered.to_json.should contain(%({"$ref":"#/definitions/nested1"}))
      Schemas.nesting(rendered).should be <= Schemas::MAX_DEPTH
      depth_of_values(rendered, key: "definitions").should eq(20)
    end

    # Addition: a moved subschema never takes the name of a definition.
    it "names a moved subschema apart from the definitions the schema has" do
      taken = {"type" => "integer"}
      schema = nested(20).merge({"$defs" => j({"nested1" => taken, "nested3" => taken})})

      definitions = Schemas.render_schema(schema)["$defs"].as_h

      definitions["nested1"].should eq(j(taken))
      definitions["nested3"].should eq(j(taken))
      definitions.keys.sort.should eq(%w[nested1 nested2 nested3 nested4])
    end

    # Addition: a definition is the last key of the rendered schema, as upstream.
    it "writes the definitions after the rest of the schema" do
      schema = j({"$defs" => {"Leaf" => {"type" => "string"}}}).as_h.merge(nested(20, {"$ref" => "#/$defs/Leaf"}))

      Schemas.render_schema(schema).keys.should eq(%w[type properties required $defs])
    end

    # Addition: keywords that hold no subschema are copied, whatever they hold.
    it "leaves values that are not subschemas where they are" do
      example = (1..20).reduce(j("deep")) { |value, _| j({"value" => value}) }
      schema = nested(20).merge({"examples" => j([example]), "properties" => nested(20)["properties"],
                                 "patternProperties" => j(true), "allOf" => j("none"), "items" => j(false)})

      rendered = Schemas.render_schema(schema)

      rendered["examples"].should eq(j([example]))
      rendered["patternProperties"].should eq(j(true))
      rendered["allOf"].should eq(j("none"))
      rendered["items"].should eq(j(false))
      depth_of_values(rendered).should eq(20)
    end
  end

  # Additions: the checks that decide whether a schema's subschemas can move.
  describe ".movable?" do
    it "takes references to whole definitions and to other documents" do
      Schemas.definition_reference?(j("#/$defs/Leaf")).should be_true
      Schemas.definition_reference?(j("#/definitions/Leaf")).should be_true
      Schemas.definition_reference?(j("https://example.com/leaf.json#/properties/a")).should be_true
      Schemas.definition_reference?(j(12)).should be_true
      Schemas.definition_reference?(j("#")).should be_false
      Schemas.definition_reference?(j("#/$defs/Leaf/items")).should be_false
      Schemas.definition_reference?(j("#/properties/a")).should be_false
    end

    it "finds references and identifiers inside arrays" do
      inside = j({"anyOf" => [{"$ref" => "#/properties/a"}]}).as_h
      identified = j({"anyOf" => [{"$id" => "https://example.com/a.json"}]}).as_h

      Schemas.references_only_definitions?(inside).should be_false
      Schemas.identified?(identified).should be_true
      Schemas.movable?(inside).should be_false
      Schemas.movable?(identified).should be_false
      Schemas.movable?(j({"$id" => "https://example.com/root.json", "anyOf" => [{"type" => "null"}]}).as_h)
        .should be_true
    end
  end

  it "renders deep tool parameters and structured output schemas within the limit" do
    tool = GeminiSpec::Tool.new("save_tree", "Saves a tree", nested(20))
    protocol = GeminiSpec.protocol

    declaration = protocol.render_tools(GeminiSpec.tools(tool)).first["functionDeclarations"][0]
    payload = protocol.render_payload([] of CrystalLLM::Message, tools: GeminiSpec.tools, temperature: nil,
      model: GeminiSpec.model, schema: {"schema" => JSON::Any.new(nested(20))})
    output = payload["generationConfig"]["responseJsonSchema"]

    Schemas.nesting(declaration["parametersJsonSchema"]).should be <= Schemas::MAX_DEPTH
    Schemas.nesting(output).should be <= Schemas::MAX_DEPTH
    depth_of_values(output.as_h).should eq(20)
  end
end
