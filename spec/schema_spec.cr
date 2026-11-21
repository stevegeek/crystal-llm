# Crystal-only: CrystalLLM::Schema, the in-tree port of the schematist DSL.

require "./spec_helper"

module SchemaSpec
  RUNTIME_CALLS = [] of String

  class RuntimeValues < CrystalLLM::Schema
    description -> { "Statuses for #{RUNTIME_CALLS.size} calls" }
    string :status, enum: ->(schema : RuntimeValues) { schema.statuses }
    string :label, examples: [-> { RUNTIME_CALLS << "label"; "first" }, "second"]
    integer :count, maximum: -> { 10 }

    getter statuses : Array(String)

    def initialize(@statuses : Array(String))
      super()
    end
  end

  class FlatPerson < CrystalLLM::Schema
    string :name, description: "Full name"
    integer :age, required: false, minimum: 0, maximum: 120
    number :score, minimum: 0.5, greater_than: 0, less_than: 10, multiple_of: 0.5
    boolean :active
    string :status, enum: %w[a b c]
    null :deleted_at, required: false
    string :email, format: "email", min_length: 3, max_length: 80, pattern: "@", title: "Email",
      default: "nobody@example.com", examples: ["a@example.com"], deprecated: true, read_only: true
  end

  class WithNested < CrystalLLM::Schema
    description "A document"
    string :title

    object :address, description: "Mailing address" do
      string :city
      string :zip, required: false
      additional_properties true
    end

    object :owner do |owner|
      owner.string :name
    end
  end

  class Address < CrystalLLM::Schema
    description "Where something is"
    string :city
  end

  class WithArrays < CrystalLLM::Schema
    array :tags, of: :string, description: "Tag list", min_items: 1, max_items: 5, unique: true
    array :people do
      object do
        string :name
      end
    end
    array :addresses, of: Address
    array :homes, of: Address.new(description: "A home")
    array :nodes, of: :node
    object :billing, of: Address, description: "Billing address"
    object :first, of: :node
    tuple :pair do
      string
      integer
    end
    tuple :open, of: :string, min_items: 1 do
      integer
    end
    array :counted do
      integer
      contains(min: 1, max: 2) { integer minimum: 10 }
    end

    define :node do
      string :id
    end
  end

  class WithComposition < CrystalLLM::Schema
    any_of :id, description: "string or int id" do
      string
      integer
    end

    one_of :shape do
      object do
        string :kind
      end
      string enum: ["none"]
    end

    all_of :both do
      string min_length: 1
      string max_length: 5
    end

    none_of :neither do
      null
    end

    none_of :none do
      null
      boolean
    end

    optional :nickname, description: "What friends say" do
      string
    end

    any_of :anything do
      any_schema
      no_schema
      raw({type: "string", const: "x"})
      title "Anything"
    end
  end

  class WithConditionals < CrystalLLM::Schema
    string :billing_type, enum: %w[card invoice]
    string :credit_card, required: false, requires: %w[cvv expiry]
    string :cvv, required: false
    string :expiry, required: false
    string :po_number, required: false

    given(billing_type: "invoice") do
      requires :po_number
      validates :po_number, type: :string, min_length: 3
      otherwise do
        requires :credit_card
      end
    end

    dependent :cvv do
      requires :credit_card
      validates :cvv, type: "string", pattern: /^[0-9]{3}$/, not_value: "000"
    end
  end

  class TwoGivens < CrystalLLM::Schema
    string :country
    string :state, required: false
    string :postal_code, required: false
    string :plan, required: false

    given(country: "US") { requires :state }
    given(country: %w[CA MX]) { requires :postal_code }
    given(plan: /^pro/) { string :seats }
    given({required: %w[state]}) { requires :country }
  end

  class CyclicDefs < CrystalLLM::Schema
    define :node do
      array :children, of: :node
    end
  end

  class Enumerated < CrystalLLM::Schema
    name "Status"
    string enum: %w[open closed]
  end

  class Keyed < CrystalLLM::Schema
    title "Lookup table"
    id "https://example.com/lookup"
    comment "Free-form"
    min_properties 1
    max_properties 9
    additional_properties({type: "string"})
    keys_matching(/^x-/) { string }
    keys { string pattern: "^[a-z-]+$" }
    raw :extra, {type: "integer"}, required: false
  end

  class RawSchema < CrystalLLM::Schema
    raw({type: "array", items: {type: "string"}})
  end

  class Empty < CrystalLLM::Schema
  end
end

describe CrystalLLM::Schema do
  describe "#to_json_schema" do
    it "is a Draft 2020-12 document titled with the class name" do
      SchemaSpec::Empty.new.to_json_schema.should eq(json_hash(<<-JSON))
        {"$schema": "https://json-schema.org/draft/2020-12/schema", "title": "SchemaSpec::Empty",
         "type": "object", "properties": {}, "required": [], "additionalProperties": false}
        JSON
    end

    it "takes a name and a description for one instance" do
      document = SchemaSpec::WithNested.new("doc", description: "This one").to_json_schema

      document["title"].should eq("doc")
      document["description"].should eq("This one")
      SchemaSpec::WithNested.new.to_json_schema["description"].should eq("A document")
      SchemaSpec::Empty.new.to_json_schema.has_key?("description").should be_false
    end

    it "describes primitive properties with their constraints and annotations" do
      document = SchemaSpec::FlatPerson.new.to_json_schema

      document["properties"].should eq(JSON.parse(<<-JSON))
        {"name": {"type": "string", "description": "Full name"},
         "age": {"type": "integer", "minimum": 0, "maximum": 120},
         "score": {"type": "number", "minimum": 0.5, "exclusiveMinimum": 0, "exclusiveMaximum": 10,
                   "multipleOf": 0.5},
         "active": {"type": "boolean"},
         "status": {"type": "string", "enum": ["a", "b", "c"]},
         "deleted_at": {"type": "null"},
         "email": {"type": "string", "minLength": 3, "maxLength": 80, "pattern": "@", "format": "email",
                   "title": "Email", "default": "nobody@example.com", "examples": ["a@example.com"],
                   "deprecated": true, "readOnly": true}}
        JSON
      document["required"].should eq(%w[name score active status email])
    end

    it "refuses an option it does not know" do
      expect_raises(ArgumentError, "unknown keyword: :colour") do
        CrystalLLM::Schema.build { string :name, colour: "red" }
      end
    end

    it "nests objects, in a block that reads as the class body does" do
      properties = SchemaSpec::WithNested.new.to_json_schema["properties"]

      properties["address"].should eq(JSON.parse(<<-JSON))
        {"type": "object",
         "properties": {"city": {"type": "string"}, "zip": {"type": "string"}},
         "required": ["city"], "additionalProperties": true, "description": "Mailing address"}
        JSON
      properties["owner"]["properties"].should eq(JSON.parse(%({"name": {"type": "string"}})))
    end

    it "describes arrays, tuples, and what they hold" do
      properties = SchemaSpec::WithArrays.new.to_json_schema["properties"]
      address = %({"type": "object", "properties": {"city": {"type": "string"}}, "required": ["city"],
                   "additionalProperties": false)

      properties["tags"].should eq(JSON.parse(<<-JSON))
        {"type": "array", "description": "Tag list", "items": {"type": "string"}, "minItems": 1, "maxItems": 5,
         "uniqueItems": true}
        JSON
      properties["people"]["items"]["properties"].should eq(JSON.parse(%({"name": {"type": "string"}})))
      properties["addresses"]["items"].should eq(JSON.parse(%(#{address}, "description": "Where something is"})))
      properties["homes"]["items"].should eq(JSON.parse(%(#{address}, "description": "A home"})))
      properties["nodes"]["items"].should eq(JSON.parse(%({"$ref": "#/$defs/node"})))
      properties["billing"].should eq(JSON.parse(%(#{address}, "description": "Billing address"})))
      properties["first"].should eq(JSON.parse(%({"$ref": "#/$defs/node"})))
      properties["pair"].should eq(JSON.parse(<<-JSON))
        {"type": "array", "prefixItems": [{"type": "string"}, {"type": "integer"}], "minItems": 2, "maxItems": 2}
        JSON
      properties["open"].should eq(JSON.parse(<<-JSON))
        {"type": "array", "prefixItems": [{"type": "integer"}], "items": {"type": "string"}, "minItems": 1}
        JSON
      properties["counted"].should eq(JSON.parse(<<-JSON))
        {"type": "array", "items": {"type": "integer"}, "contains": {"type": "integer", "minimum": 10},
         "minContains": 1, "maxContains": 2}
        JSON
    end

    it "lists the definitions references point at" do
      document = SchemaSpec::WithArrays.new.to_json_schema

      document["$defs"].should eq(JSON.parse(<<-JSON))
        {"node": {"type": "object", "properties": {"id": {"type": "string"}}, "required": ["id"],
                  "additionalProperties": false}}
        JSON
      SchemaSpec::WithArrays.reference(:root).should eq(json_hash(%({"$ref": "#"})))
      SchemaSpec::WithArrays.definitions.keys.should eq(["node"])
    end

    it "composes schemas" do
      properties = SchemaSpec::WithComposition.new.to_json_schema["properties"]

      properties["id"].should eq(JSON.parse(<<-JSON))
        {"description": "string or int id", "anyOf": [{"type": "string"}, {"type": "integer"}]}
        JSON
      properties["shape"]["oneOf"][1].should eq(JSON.parse(%({"type": "string", "enum": ["none"]})))
      properties["shape"]["oneOf"][0]["required"].should eq(["kind"])
      properties["both"]["allOf"].as_a.size.should eq(2)
      properties["neither"].should eq(JSON.parse(%({"not": {"type": "null"}})))
      properties["none"].should eq(JSON.parse(%({"not": {"anyOf": [{"type": "null"}, {"type": "boolean"}]}})))
      properties["nickname"].should eq(JSON.parse(<<-JSON))
        {"description": "What friends say", "anyOf": [{"type": "string"}, {"type": "null"}]}
        JSON
      properties["anything"].should eq(JSON.parse(<<-JSON))
        {"title": "Anything", "anyOf": [true, false, {"type": "string", "const": "x"}]}
        JSON
    end

    it "states one condition inline, with what a property requires and depends on" do
      document = SchemaSpec::WithConditionals.new.to_json_schema

      document["if"].should eq(JSON.parse(<<-JSON))
        {"properties": {"billing_type": {"const": "invoice"}}, "required": ["billing_type"]}
        JSON
      document["then"].should eq(JSON.parse(<<-JSON))
        {"properties": {"po_number": {"type": "string", "minLength": 3}}, "required": ["po_number"]}
        JSON
      document["else"].should eq(JSON.parse(%({"required": ["credit_card"]})))
      document["dependentRequired"].should eq(JSON.parse(%({"credit_card": ["cvv", "expiry"]})))
      document["dependentSchemas"].should eq(JSON.parse(<<-JSON))
        {"cvv": {"properties": {"cvv": {"type": "string", "pattern": "^[0-9]{3}$", "not": {"const": "000"}}},
                 "required": ["credit_card"]}}
        JSON
    end

    it "states several conditions together" do
      conditions = SchemaSpec::TwoGivens.new.to_json_schema["allOf"].as_a

      conditions.map(&.["if"]).should eq(JSON.parse(<<-JSON).as_a)
        [{"properties": {"country": {"const": "US"}}, "required": ["country"]},
         {"properties": {"country": {"enum": ["CA", "MX"]}}, "required": ["country"]},
         {"properties": {"plan": {"pattern": "^pro"}}, "required": ["plan"]},
         {"required": ["state"]}]
        JSON
      conditions[2]["then"].should eq(JSON.parse(<<-JSON))
        {"properties": {"seats": {"type": "string"}}, "required": ["seats"]}
        JSON
      SchemaSpec::TwoGivens.conditions.size.should eq(4)
    end

    it "refuses a condition on nothing, and a validation it does not know" do
      expect_raises(ArgumentError, "given requires a condition") { CrystalLLM::Schema.build { given { requires :x } } }
      expect_raises(ArgumentError, "unknown validates option: :colour") do
        CrystalLLM::Schema.build { dependent(:x) { validates :y, colour: "red" } }
      end
    end

    it "is whatever a type without a name says it is" do
      SchemaSpec::Enumerated.new.to_json_schema.should eq(json_hash(<<-JSON))
        {"$schema": "https://json-schema.org/draft/2020-12/schema", "title": "Status", "type": "string",
         "enum": ["open", "closed"]}
        JSON
      SchemaSpec::RawSchema.new.to_json_schema["items"].should eq(JSON.parse(%({"type": "string"})))
      SchemaSpec::Enumerated.name.should eq("Status")
      SchemaSpec::Enumerated.definition.self_schema.should_not be_nil
    end

    it "carries annotations, core keywords, and key constraints" do
      document = SchemaSpec::Keyed.new.to_json_schema

      document["title"].should eq("Lookup table")
      document["$id"].should eq("https://example.com/lookup")
      document["$comment"].should eq("Free-form")
      document["minProperties"].should eq(1)
      document["maxProperties"].should eq(9)
      document["additionalProperties"].should eq(JSON.parse(%({"type": "string"})))
      document["patternProperties"].should eq(JSON.parse(%({"^x-": {"type": "string"}})))
      document["propertyNames"].should eq(JSON.parse(%({"type": "string", "pattern": "^[a-z-]+$"})))
      document["properties"].should eq(JSON.parse(%({"extra": {"type": "integer"}})))
      document["required"].as_a.should be_empty
      SchemaSpec::Keyed.title.should eq("Lookup table")
      SchemaSpec::Keyed.annotations.keys.should eq(["title"])
      SchemaSpec::Keyed.core_keywords.keys.should eq(["$id", "$comment"])
      SchemaSpec::Keyed.object_keywords.has_key?("minProperties").should be_true
      SchemaSpec::Keyed.dependencies.should be_empty
    end

    it "keeps the declarations of each class apart" do
      SchemaSpec::Empty.properties.should be_empty
      SchemaSpec::FlatPerson.properties.keys.first.should eq("name")
      SchemaSpec::FlatPerson.required_properties.should contain("name")
    end
  end

  describe "#to_json" do
    it "is the document as JSON" do
      JSON.parse(SchemaSpec::FlatPerson.new.to_json).as_h.should eq(SchemaSpec::FlatPerson.new.to_json_schema)
      JSON.parse({"schema" => SchemaSpec::Empty.new}.to_json)["schema"]["title"].should eq("SchemaSpec::Empty")
    end
  end

  describe ".build" do
    it "builds a schema from a block, for a shape known only while the program runs" do
      fields = %w[city country]
      schema = CrystalLLM::Schema.build("place", description: "Somewhere") do
        fields.each { |field| string field }
        integer :population, required: false
      end

      schema.to_json_schema.should eq(json_hash(<<-JSON))
        {"$schema": "https://json-schema.org/draft/2020-12/schema", "title": "place", "description": "Somewhere",
         "type": "object",
         "properties": {"city": {"type": "string"}, "country": {"type": "string"},
                        "population": {"type": "integer"}},
         "required": ["city", "country"], "additionalProperties": false}
        JSON
    end

    it "is titled Schema without a name" do
      CrystalLLM::Schema.build { string :city }.to_json_schema["title"].should eq("Schema")
    end

    it "takes the builder as the block's parameter too" do
      schema = CrystalLLM::Schema.build { |fields| fields.string :city }

      schema.to_json_schema["required"].should eq(["city"])
    end
  end

  describe "validation" do
    it "refuses definitions that refer to each other in a circle" do
      SchemaSpec::CyclicDefs.valid?.should be_false
      SchemaSpec::CyclicDefs.new.valid?.should be_false
      expect_raises(CrystalLLM::Schema::ValidationError, "Circular reference detected involving 'node'") do
        SchemaSpec::CyclicDefs.new.to_json_schema
      end
      expect_raises(CrystalLLM::Schema::ValidationError) { SchemaSpec::CyclicDefs.validate! }
    end

    it "accepts definitions that do not" do
      SchemaSpec::WithArrays.valid?.should be_true
      SchemaSpec::WithArrays.new.validate!.should be_nil
    end
  end

  describe "errors" do
    it "refuses an array that does not say what it holds" do
      expect_raises(CrystalLLM::Schema::InvalidArrayTypeError, /Invalid array type: nil/) do
        CrystalLLM::Schema.build { array :tags }
      end
      expect_raises(CrystalLLM::Schema::InvalidArrayTypeError, /Invalid array type: 42/) do
        CrystalLLM::Schema.build { array :tags, of: 42 }
      end
    end

    it "refuses an object without a block or a schema" do
      expect_raises(CrystalLLM::Schema::InvalidObjectTypeError, /needs a block or an `of:` schema/) do
        CrystalLLM::Schema.build { object :address }
      end
      expect_raises(CrystalLLM::Schema::InvalidObjectTypeError, /Invalid object type: 42/) do
        CrystalLLM::Schema.build { object :address, of: 42 }
      end
    end

    it "names an unknown schema type" do
      CrystalLLM::Schema::InvalidSchemaTypeError.new("matrix").message.should eq("Unknown schema type: matrix")
    end
  end

  describe "Proc values" do
    it "resolves them for each instance when it renders" do
      SchemaSpec::RUNTIME_CALLS.clear
      open = SchemaSpec::RuntimeValues.new(%w[open closed]).to_json_schema
      SchemaSpec::RUNTIME_CALLS.should eq(["label"])
      closed = SchemaSpec::RuntimeValues.new(%w[closed]).to_json_schema

      open["description"].should eq("Statuses for 0 calls")
      open["properties"]["status"]["enum"].should eq(JSON.parse(%(["open", "closed"])))
      closed["properties"]["status"]["enum"].should eq(JSON.parse(%(["closed"])))
      closed["description"].should eq("Statuses for 1 calls")
      open["properties"]["label"]["examples"].should eq(JSON.parse(%(["first", "second"])))
      open["properties"]["count"]["maximum"].should eq(10)
      SchemaSpec::RUNTIME_CALLS.should eq(%w[label label])
      open.to_json.should_not contain("deferred")
    end

    it "resolves them in a schema built at run time" do
      limit = 3
      schema = CrystalLLM::Schema.build("Built") do
        array :tags, of: :string, max_items: -> { limit }
      end
      limit = 5

      schema.to_json_schema["properties"]["tags"]["maxItems"].should eq(5)
    end
  end
end
