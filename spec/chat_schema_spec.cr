# ported from spec/ruby_llm/chat_schema_spec.rb @ ruby_llm 2.3.0
# The live examples (each structured output model, and "handles complex
# nested schemas") run against the scripted provider: they check the schema
# the chat hands the provider and how the answer is read back. Not ported:
# none.

require "./spec_helper"
require "./support/chat_helpers"

module ChatSchemaSpec
  class PersonSchemaClass < CrystalLLM::Schema
    string :name
    number :age
  end

  module MyApp::Nested
    class TestSchema < CrystalLLM::Schema
      string :name
    end
  end

  class SchemaToolTestWeather < CrystalLLM::Tool
    description "Gets current weather for a location"
    parameter :location, description: "City name"

    def self.tool_name : String
      "schema_tool_test_weather"
    end

    def execute(location : String)
      "Weather in #{location}: 20°C"
    end
  end

  def self.person_schema : Hash(String, JSON::Any)
    JSON.parse(<<-JSON).as_h
      {
        "type": "object",
        "properties": {"name": {"type": "string"}, "age": {"type": "integer"}},
        "required": ["name", "age"],
        "additionalProperties": false
      }
      JSON
  end

  def self.complex_schema : Hash(String, JSON::Any)
    JSON.parse(<<-JSON).as_h
      {
        "type": "object",
        "properties": {
          "users": {
            "type": "array",
            "items": {
              "type": "object",
              "properties": {
                "name": {"type": "string"},
                "role": {"type": "string", "enum": ["admin", "user", "guest"]}
              },
              "required": ["name", "role"],
              "additionalProperties": false
            }
          },
          "metadata": {
            "type": "object",
            "properties": {"created_at": {"type": "string"}, "version": {"type": "integer"}},
            "required": ["created_at", "version"],
            "additionalProperties": false
          }
        },
        "required": ["users", "metadata"],
        "additionalProperties": false
      }
      JSON
  end

  def self.answer(content : String) : CrystalLLM::Message
    CrystalLLM::Message.new(role: :assistant, content: content, model: "scripted-1", input_tokens: 1,
      output_tokens: 1)
  end
end

describe CrystalLLM::Chat do
  describe "#with_schema" do
    it "removes the schema with with_schema(nil)" do
      chat = ChatSpec.chat.with_schema(ChatSchemaSpec.person_schema)

      chat.with_schema(nil)

      chat.schema.should be_nil
    end

    context "with scripted/scripted-1" do
      it "accepts a JSON schema and returns structured output" do
        calls = ChatSpec.script(ChatSchemaSpec.answer(%({"name": "John", "age": 30})))

        response = ChatSpec.scripted_chat
          .with_schema(ChatSchemaSpec.person_schema)
          .ask("Generate a person named John who is 30 years old")

        response.content.should be_a(String)
        response.parsed.not_nil!.as_h?.should_not be_nil
        response.parsed.not_nil!["name"].should eq("John")
        response.parsed.not_nil!["age"].should eq(30)
        schema = calls.first.schema.not_nil!
        schema["name"].should eq("response")
        schema["schema"].should eq(JSON::Any.new(ChatSchemaSpec.person_schema))
      end

      it "accepts schema regardless of model capabilities" do
        ChatSpec.script
        chat = ChatSpec.scripted_chat
        chat.model.supports?(:structured_output).should be_false

        chat.with_schema(ChatSchemaSpec.person_schema)

        chat.schema.should_not be_nil
      end

      it "allows removing schema mid-conversation" do
        calls = ChatSpec.script(ChatSchemaSpec.answer(%({"name": "Bob", "age": 41})),
          ChatSchemaSpec.answer("Ruby is a programming language."))
        chat = ChatSpec.scripted_chat

        chat.with_schema(ChatSchemaSpec.person_schema)
        response1 = chat.ask("Generate a person named Bob")

        response1.content.should be_a(String)
        response1.parsed.not_nil!.as_h?.should_not be_nil
        response1.parsed.not_nil!["name"].as_s.should_not be_empty
        response1.parsed.not_nil!["age"].as_i?.should_not be_nil

        chat.with_schema(nil)
        response2 = chat.ask("Now just tell me about Ruby")

        response2.content.should be_a(String)
        response2.content.not_nil!.should contain("Ruby")
        calls.map(&.schema.nil?).should eq([false, true])
      end

      it "accepts Schema class instances and returns structured output" do
        calls = ChatSpec.script(ChatSchemaSpec.answer(%({"name": "Alice", "age": 28})))

        response = ChatSpec.scripted_chat
          .with_schema(ChatSchemaSpec::PersonSchemaClass)
          .ask("Generate a person named Alice who is 28 years old")

        response.content.should be_a(String)
        response.parsed.not_nil!.as_h?.should_not be_nil
        response.parsed.not_nil!["name"].should eq("Alice")
        response.parsed.not_nil!["age"].should eq(28)
        schema = calls.first.schema.not_nil!
        schema["name"].should eq("ChatSchemaSpec__PersonSchemaClass")
        schema["schema"]["properties"].as_h.keys.should eq(%w[name age])
      end
    end

    describe "schema name sanitization" do
      it "sanitizes :: from namespaced Schema class names" do
        chat = ChatSpec.chat
        chat.with_schema(ChatSchemaSpec::MyApp::Nested::TestSchema)
        schema = chat.schema.not_nil!

        schema["name"].should eq("ChatSchemaSpec__MyApp__Nested__TestSchema")
        schema["name"].as_s.should match(/\A[a-zA-Z0-9_-]+\z/)
      end

      it "sanitizes :: from plain hash schema names" do
        chat = ChatSpec.chat
        chat.with_schema({
          name:   "Some::Namespaced::Schema",
          schema: {type: "object", properties: {} of String => String},
        })

        chat.schema.not_nil!["name"].should eq("Some__Namespaced__Schema")
      end

      it "falls back to title for a bare JSON Schema document" do
        chat = ChatSpec.chat
        chat.with_schema({
          "$schema"    => "https://json-schema.org/draft/2020-12/schema",
          "title"      => "PersonSchema",
          "type"       => "object",
          "properties" => {} of String => String,
        })

        chat.schema.not_nil!["name"].should eq("PersonSchema")
      end

      it "prefers name over title when both are present" do
        chat = ChatSpec.chat
        chat.with_schema({
          name:   "EnvelopeName",
          title:  "DocumentTitle",
          schema: {type: "object", properties: {} of String => String},
        })

        chat.schema.not_nil!["name"].should eq("EnvelopeName")
      end

      it "uses response as default name when no name is provided" do
        chat = ChatSpec.chat
        chat.with_schema({type: "object", properties: {} of String => String})

        chat.schema.not_nil!["name"].should eq("response")
      end

      it "uses response as default name when provided name is empty" do
        chat = ChatSpec.chat
        chat.with_schema({
          name:   "",
          schema: {type: "object", properties: {} of String => String},
        })

        chat.schema.not_nil!["name"].should eq("response")
      end
    end

    # When both schema and tools are used, intermediate tool-call responses
    # may contain JSON-like text content. Content is never auto-parsed: it
    # must stay a plain String on every message so it serializes correctly
    # on the next API call. #parsed gives the Hash on demand.
    describe "schema with tool calls" do
      it "does not parse tool-call response content as JSON when schema is set" do
        tool_call = CrystalLLM::ToolCall.new(id: "call_1", name: "schema_tool_test_weather",
          arguments: {"location" => JSON::Any.new("Berlin")})
        ChatSpec.script(
          CrystalLLM::Message.new(role: :assistant, content: %({"name": "partial"}), tool_calls: [tool_call]),
          CrystalLLM::Message.new(role: :assistant, content: %({"name": "John", "age": 30})))
        chat = ChatSpec.scripted_chat.with_tools(ChatSchemaSpec::SchemaToolTestWeather)
          .with_schema(ChatSchemaSpec.person_schema)

        response = chat.ask("What is the weather and generate a person named John who is 30?")

        tool_call_msg = chat.messages.find! { |message| message.role == "assistant" && message.tool_call? }
        tool_call_msg.content.should be_a(String)
        tool_call_msg.content.should eq(%({"name": "partial"}))

        response.content.should be_a(String)
        response.parsed.not_nil!["name"].should eq("John")
        response.parsed.not_nil!["age"].should eq(30)
      end
    end

    describe "complex schemas" do
      it "scripted/scripted-1 handles complex nested schemas" do
        calls = ChatSpec.script(ChatSchemaSpec.answer(<<-JSON))
          {"users": [{"name": "Ada", "role": "admin"}, {"name": "Linus", "role": "user"}],
           "metadata": {"created_at": "2026-01-01", "version": 1}}
          JSON
        chat = ChatSpec.scripted_chat

        response = chat
          .with_schema(ChatSchemaSpec.complex_schema)
          .ask("Generate a response with 2 users and metadata with version 1")

        response.content.should be_a(String)
        parsed = response.parsed.not_nil!
        parsed.as_h?.should_not be_nil
        parsed["users"].as_a?.should_not be_nil
        parsed["users"].as_a.size.should be >= 2
        parsed["metadata"]["version"].should eq(1)
        calls.first.schema.not_nil!["schema"].should eq(JSON::Any.new(ChatSchemaSpec.complex_schema))
      end
    end
  end
end
