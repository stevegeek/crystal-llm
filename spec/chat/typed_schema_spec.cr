# Crystal-only: typed structured output (`Chat#with_schema(T)`,
# `Chat#ask_as`), which ruby_llm has no counterpart for.

require "../spec_helper"
require "../support/chat_helpers"

module TypedSchemaSpec
  struct Weather
    include JSON::Serializable

    getter location : String
    getter temperature : Int32
    getter raining : Bool

    @[JSON::Field(key: "wind_speed")]
    getter wind : Float64?

    getter alerts : Array(String)
  end

  struct Geo
    include JSON::Serializable

    @[JSON::Field(key: "lat")]
    getter latitude : Float64
    getter longitude : Float64
  end

  struct City
    include JSON::Serializable

    getter name : String
    getter geo : Geo
    getter landmarks : Array(Geo)
    getter nickname : String?
  end

  class PersonSchema < CrystalLLM::Schema
    string :name
  end

  # Neither a Schema nor JSON::Serializable: its instance has to_json_schema.
  class Described
    def to_json_schema : Hash(String, JSON::Any)
      {"type" => JSON::Any.new("object"), "title" => JSON::Any.new("described")}
    end
  end

  def self.answer(content : String) : CrystalLLM::Message
    CrystalLLM::Message.new(role: :assistant, content: content, input_tokens: 1, output_tokens: 1)
  end
end

describe CrystalLLM::Chat do
  describe "typed structured output" do
    it "derives a JSON schema from a struct type's instance variables" do
      chat = ChatSpec.chat.with_schema(TypedSchemaSpec::Weather)

      schema = chat.schema.not_nil!
      schema["name"].should eq("Weather")
      definition = schema["schema"].as_h
      properties = definition["properties"].as_h
      properties["location"]["type"].should eq("string")
      properties["temperature"]["type"].should eq("integer")
      properties["raining"]["type"].should eq("boolean")
      properties["wind_speed"]["type"].should eq("number")
      properties["alerts"]["type"].should eq("array")
      properties["alerts"]["items"]["type"].should eq("string")
      definition["required"].as_a.map(&.as_s).should eq(%w[location temperature raining alerts])
    end

    it "derives nested object schemas for nested structs and arrays of them" do
      definition = ChatSpec.chat.with_schema(TypedSchemaSpec::City).schema.not_nil!["schema"].as_h
      properties = definition["properties"].as_h

      geo = properties["geo"].as_h
      geo["type"].should eq("object")
      geo["properties"].as_h.keys.should eq(%w[lat longitude])
      geo["required"].as_a.map(&.as_s).should eq(%w[lat longitude])
      properties["landmarks"]["items"]["properties"].as_h.has_key?("lat").should be_true
      definition["required"].as_a.map(&.as_s).should eq(%w[name geo landmarks])
    end

    it "keeps the Schema and to_json_schema classes on their own paths" do
      ChatSpec.chat.with_schema(TypedSchemaSpec::PersonSchema).schema.not_nil!["schema"]["properties"]["name"]["type"]
        .should eq("string")
      ChatSpec.chat.with_schema(TypedSchemaSpec::Described).schema.not_nil!["name"].should eq("described")
    end

    it "asks and deserializes the answer into the type" do
      calls = ChatSpec.script(TypedSchemaSpec.answer(
        %({"location":"Berlin","temperature":17,"raining":true,"wind_speed":4.5,"alerts":["wind"]})))
      chat = ChatSpec.scripted_chat

      result = chat.ask_as("weather in Berlin?", TypedSchemaSpec::Weather)

      {result.location, result.temperature, result.raining, result.wind, result.alerts}
        .should eq({"Berlin", 17, true, 4.5, ["wind"]})
      calls.first.schema.not_nil!["name"].should eq("Weather")
      chat.messages.last.content.should eq(
        %({"location":"Berlin","temperature":17,"raining":true,"wind_speed":4.5,"alerts":["wind"]}))
    end

    it "tolerates an absent nilable field" do
      ChatSpec.script(TypedSchemaSpec.answer(%({"location":"Mars","temperature":-60,"raining":false,"alerts":[]})))

      result = ChatSpec.scripted_chat.ask_as("weather on Mars?", TypedSchemaSpec::Weather)

      result.wind.should be_nil
      result.alerts.should be_empty
    end

    it "raises SchemaResponseError for an answer without content" do
      ChatSpec.script(CrystalLLM::Message.new(role: :assistant, content: nil, input_tokens: 1, output_tokens: 1))

      expect_raises(CrystalLLM::SchemaResponseError) do
        ChatSpec.scripted_chat.ask_as("weather?", TypedSchemaSpec::Weather)
      end
    end
  end
end
