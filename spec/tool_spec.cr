# ported from spec/ruby_llm/tool_spec.rb @ ruby_llm 2.3.0

require "./spec_helper"

module ToolSpec
  record Money, cents : Int32 do
    include JSON::Serializable
  end

  record Report, data : JSON::Any do
    include JSON::Serializable
  end

  class SampleTool < CrystalLLM::Tool
  end

  class AnotherSample < CrystalLLM::Tool
  end

  class SàmpleTòol < CrystalLLM::Tool
  end

  class SampleΨTool < CrystalLLM::Tool
  end

  class DescribedTool < CrystalLLM::Tool
    description "Does a thing"
  end

  class TimedTool < CrystalLLM::Tool
    max_run_time 7200
  end

  class TimedChild < TimedTool
  end

  class ParamDescriptionTool < CrystalLLM::Tool
    parameter :city, description: "City name"

    def execute(city : String)
      city
    end
  end

  class OverriddenNameTool < CrystalLLM::Tool
    def self.tool_name : String
      "weather"
    end
  end

  class ClassNameTool < CrystalLLM::Tool
    def self.name : String
      "Weather"
    end
  end

  class InstanceNamedTool < CrystalLLM::Tool
    def name : String
      "custom"
    end
  end

  class SignatureTool < CrystalLLM::Tool
    def execute(questions : Array(JSON::Any))
      questions
    end
  end

  class FlexibleTool < CrystalLLM::Tool
    def execute(questions : Array(Int32), extra : CrystalLLM::Tool::Rest)
      {questions: questions, extra: extra}
    end
  end

  class ManualArgumentErrorTool < CrystalLLM::Tool
    def execute(questions : Array(JSON::Any))
      raise ArgumentError.new("bad value provided")
    end
  end

  class NoArgumentTool < CrystalLLM::Tool
    def execute
      "ok"
    end
  end

  class AuditedTool < CrystalLLM::Tool
    def execute(query : String, tool_call : CrystalLLM::ToolCall? = nil)
      {query: query, tool_call_id: tool_call.try(&.id)}
    end
  end

  class PlainTool < CrystalLLM::Tool
    def execute(query : String)
      query
    end
  end

  class SavedTask < CrystalLLM::Task
  end

  # Pauses on a Task, and finishes once its data says it is signed.
  class SigningTool < CrystalLLM::Tool
    def execute(contract : String)
      CrystalLLM::Task.new(status: :input_required, data: {"signed" => false})
    end

    def resume(task : CrystalLLM::Task, arguments : Hash(String, JSON::Any))
      task.data["signed"].as_bool ? "Signed #{arguments["contract"]} (#{task.class.name})" : task
    end

    def task(state : Hash(String, JSON::Any), *, tool_call : CrystalLLM::ToolCall? = nil) : CrystalLLM::Task
      SavedTask.load(state, tool_call: tool_call)
    end
  end

  class InferredSignatureTool < CrystalLLM::Tool
    def execute(query, limit = "5")
      [query.as_s, limit]
    end
  end

  class ExplicitParamTool < CrystalLLM::Tool
    parameter :query, description: "Search query"

    def execute(query : String, internal : String)
      [query, internal]
    end
  end

  class SchemaMetadataTool < CrystalLLM::Tool
    parameters do
      object :window, description: "Time window to schedule" do
        string :start, description: "ISO start"
      end
    end

    def execute(window : Hash(String, JSON::Any))
      window
    end
  end

  class PersonSchema < CrystalLLM::Schema
    string :name
  end

  class SchemaClassTool < CrystalLLM::Tool
    parameters PersonSchema
  end

  class SchemaHashTool < CrystalLLM::Tool
    parameters({type: "object", properties: {city: {type: "string"}}})
  end

  class ReportingTool < CrystalLLM::Tool
    def execute
      progress "Working", value: 1, total: 2
      "done"
    end
  end

  enum Units
    Metric
    Imperial
  end

  # The types `execute` can declare for its arguments.
  class TypedTool < CrystalLLM::Tool
    DEFAULT_LIMIT = 5

    def execute(city : String, latitude : Float64, days : Int32, detailed : Bool, tags : Array(String),
                options : Hash(String, Int64), units : Units = Units::Metric, limit : Int32 = DEFAULT_LIMIT,
                note : String? = nil, id : String | Int64 = "none", anything : JSON::Any = JSON::Any.new(nil))
      {city: city, latitude: latitude, days: days, detailed: detailed, tags: tags, options: options,
       units: units.to_s, limit: limit, note: note, id: id, anything: anything}
    end
  end

  class TypedChild < TypedTool
    description "Inherits its parent's execute"
  end

  class DeclaredTypedTool < CrystalLLM::Tool
    parameter :count, description: "How many"
    parameter :label, type: :integer, description: "Declared with a type of its own"

    def execute(count : Int32, label : String)
      "#{count} #{label}"
    end
  end

  class Crm < CrystalLLM::Tool
    description "Customer records"
    namespace :crm, description: "Customer records and orders"
    requires_approval
    exclusive
    provider_options cache_control: {type: "ephemeral"}
    parameter :id, description: "Customer id"

    def execute(id : String)
      "customer #{id}"
    end
  end

  class CrmChild < Crm
    namespace nil
  end

  class ResolvedTool < CrystalLLM::Tool
    requires_approval { |tool_call| tool_call.name == "safe" ? true : nil }
  end

  class DeferredTool < CrystalLLM::Tool
    defer
  end

  class DeferredChild < DeferredTool
  end

  class LimitedTool < CrystalLLM::Tool
    inline_limit 50_000
  end

  class LimitedChild < LimitedTool
  end

  class UnlimitedTool < CrystalLLM::Tool
    inline_limit false
  end

  class HaltingTool < CrystalLLM::Tool
    def execute(category : String)
      halt "Filed as #{category}" if category == "billing"
      halt({category: category}) if category == "data"
      "Routed #{category}"
    end
  end

  class AttachmentTool < CrystalLLM::Tool
    def execute
      ["here it is", CrystalLLM::Attachment.new(IO::Memory.new("bytes"), filename: "a.txt")]
    end
  end

  class SearchTool < CrystalLLM::Tool
    def execute
      CrystalLLM::SearchResults.new(title: "A", text: "found")
    end
  end

  def self.attachment : CrystalLLM::Attachment
    CrystalLLM::Attachment.new(IO::Memory.new("bytes"), filename: "a.txt")
  end
end

private def error_result(message : String) : JSON::Any
  JSON::Any.new({"error" => JSON::Any.new(message)})
end

describe CrystalLLM::Tool do
  describe ".description" do
    it "sets and returns the tool description" do
      ToolSpec::DescribedTool.description.should eq("Does a thing")
      ToolSpec::DescribedTool.new.description.should eq("Does a thing")
      ToolSpec::SampleTool.description.should be_nil
    end
  end

  describe ".max_run_time" do
    it "sets the run time that subclasses inherit" do
      ToolSpec::TimedTool.new.max_run_time.should eq(7200)
      ToolSpec::TimedChild.max_run_time.should eq(7200)
    end

    it "leaves the configured run time in place by default" do
      ToolSpec::SampleTool.new.max_run_time.should be_nil
    end
  end

  describe ".parameter" do
    it "accepts a description for the parameter" do
      ToolSpec::ParamDescriptionTool.declared_parameters["city"].description.should eq("City name")
      ToolSpec::ParamDescriptionTool.new.declared_parameters.keys.should eq(["city"])
    end

    it "builds a parameter that is a required string by default" do
      parameter = CrystalLLM::Parameter.new(:city)

      parameter.name.should eq("city")
      parameter.type.should eq("string")
      parameter.description.should be_nil
      parameter.required.should be_true
      parameter.required?.should be_true
      parameter.typed?.should be_false
    end
  end

  describe ".parameters" do
    it "requires a schema or a block" do
      expect_raises(ArgumentError, /schema or a block/) { ToolSpec::SampleTool.parameters }
      expect_raises(ArgumentError, /schema or a block/) { ToolSpec::SampleTool.parameters(nil) }
    end

    it "takes a Schema class" do
      ToolSpec::SchemaClassTool.new.parameters_schema.should eq(json_hash(<<-JSON))
        {"type": "object", "properties": {"name": {"type": "string"}}, "required": ["name"],
         "additionalProperties": false}
        JSON
    end

    it "takes a schema Hash" do
      ToolSpec::SchemaHashTool.new.parameters_schema.should eq(
        json_hash(%({"type": "object", "properties": {"city": {"type": "string"}}})))
    end
  end

  describe ".tool_name" do
    it "derives the model-facing name without instantiating the tool" do
      ToolSpec::SampleTool.tool_name.should eq("tool_spec--sample")
    end

    it "is what the instance name delegates to" do
      ToolSpec::OverriddenNameTool.new.name.should eq("weather")
    end

    it "follows a class name override" do
      ToolSpec::ClassNameTool.tool_name.should eq("weather")
      ToolSpec::ClassNameTool.new.name.should eq("weather")
    end

    it "derives the name once" do
      ToolSpec::SampleTool.tool_name.should be(ToolSpec::SampleTool.tool_name)
    end
  end

  describe "#name" do
    it "converts class name to snake_case and removes _tool suffix" do
      ToolSpec::SampleTool.new.name.should eq("tool_spec--sample")
    end

    it "keeps an instance-level override working" do
      ToolSpec::InstanceNamedTool.new.name.should eq("custom")
      ToolSpec::InstanceNamedTool.tool_name.should eq("tool_spec--instance_named")
    end

    it "normalizes class name Unicode characters to ASCII" do
      ToolSpec::SàmpleTòol.new.name.should eq("tool_spec--sample")
    end

    it "handles class names with unsupported characters" do
      ToolSpec::SampleΨTool.new.name.should eq("tool_spec--sample")
    end

    it "handles class names without Tool suffix" do
      ToolSpec::AnotherSample.new.name.should eq("tool_spec--another_sample")
    end

    it "strips :: for class in module namespace" do
      ToolSpec::SampleTool.new.name.should eq("tool_spec--sample")
    end
  end

  describe ".namespace" do
    it "puts the tool in a namespace with a description" do
      tool = ToolSpec::Crm.new

      ToolSpec::Crm.namespace.should eq("crm")
      tool.namespace.should eq("crm")
      tool.namespace_description.should eq("Customer records and orders")
      tool.qualified_name.should eq("crm_tool_spec--crm")
    end

    it "is removed from a subclass with nil" do
      tool = ToolSpec::CrmChild.new

      tool.namespace.should be_nil
      tool.namespace_description.should be_nil
      tool.qualified_name.should eq(tool.name)
      ToolSpec::Crm.namespace.should eq("crm")
    end

    it "is nil by default" do
      ToolSpec::SampleTool.new.namespace.should be_nil
      ToolSpec::SampleTool.new.qualified_name.should eq("tool_spec--sample")
    end
  end

  describe "inherited declarations" do
    it "copies what the parent declared" do
      child = ToolSpec::CrmChild.new

      child.description.should eq("Customer records")
      child.requires_approval?.should be_true
      child.exclusive?.should be_true
      child.provider_options.should eq(json_hash(%({"cache_control": {"type": "ephemeral"}})))
      child.declared_parameters.keys.should eq(["id"])
    end

    it "keeps a subclass's parameters and provider options apart from its parent's" do
      ToolSpec::CrmChild.declared_parameters.should_not be(ToolSpec::Crm.declared_parameters)
      ToolSpec::CrmChild.provider_options.should_not be(ToolSpec::Crm.provider_options)
    end
  end

  describe ".requires_approval" do
    it "is off by default" do
      ToolSpec::SampleTool.requires_approval?.should be_false
      ToolSpec::SampleTool.new.requires_approval?.should be_false
      ToolSpec::SampleTool.new.approval_resolver.should be_nil
    end

    it "declares that calls need approval" do
      ToolSpec::Crm.requires_approval?.should be_true
      ToolSpec::Crm.new.requires_approval?(CrystalLLM::ToolCall.new(id: "1", name: "crm")).should be_true
      ToolSpec::Crm.approval_resolver.should be_nil
    end

    it "keeps a resolver that decides for a tool call" do
      resolver = ToolSpec::ResolvedTool.new.approval_resolver.not_nil!

      resolver.call(CrystalLLM::ToolCall.new(id: "1", name: "safe")).should be_true
      resolver.call(CrystalLLM::ToolCall.new(id: "2", name: "other")).should be_nil
    end
  end

  describe ".exclusive" do
    it "is off by default" do
      ToolSpec::SampleTool.exclusive?.should be_false
      ToolSpec::SampleTool.new.exclusive?.should be_false
    end

    it "declares that the tool runs by itself" do
      ToolSpec::Crm.exclusive?.should be_true
      ToolSpec::Crm.new.exclusive?.should be_true
    end
  end

  describe ".provider_options" do
    it "is empty by default" do
      ToolSpec::SampleTool.provider_options.should be_empty
      ToolSpec::SampleTool.new.provider_options.should be_empty
    end

    it "refuses nil" do
      expect_raises(ArgumentError, "provider_options does not accept nil") { ToolSpec::SampleTool.provider_options(nil) }
    end

    it "takes a Hash" do
      ToolSpec::AnotherSample.provider_options({"cache_control" => {"type" => "ephemeral"}})
        .should eq(ToolSpec::AnotherSample)
      ToolSpec::AnotherSample.provider_options.should eq(json_hash(%({"cache_control": {"type": "ephemeral"}})))
    end
  end

  describe ".defer" do
    it "is off by default" do
      ToolSpec::SampleTool.deferred?.should be_false
    end

    it "defers the class and its subclasses only" do
      ToolSpec::DeferredTool.deferred?.should be_true
      ToolSpec::DeferredChild.deferred?.should be_true
      ToolSpec::SampleTool.deferred?.should be_false
    end
  end

  describe "#defer" do
    it "defers one instance of a tool class" do
      tool = ToolSpec::PlainTool.new

      tool.defer.should be(tool)
      tool.deferred?.should be_true
      ToolSpec::PlainTool.new.deferred?.should be_false
    end
  end

  describe ".inline_limit" do
    it "declares how long its results may be before a chat saves them as files" do
      ToolSpec::LimitedTool.new.inline_limit.should eq(50_000)
      ToolSpec::LimitedChild.inline_limit.should eq(50_000)
      ToolSpec::UnlimitedTool.inline_limit.should be_false
      ToolSpec::SampleTool.new.inline_limit.should be_nil
    end

    it "takes only a positive whole number of characters or false" do
      [0, -5, true].each do |value|
        expect_raises(ArgumentError, "inline_limit takes a positive number of characters or false") do
          ToolSpec::SampleTool.inline_limit(value)
        end
      end
      ToolSpec::SampleTool.inline_limit.should be_nil
    end
  end

  describe "#call" do
    it "returns an error hash for unknown keyword arguments" do
      result = ToolSpec::SignatureTool.new.call(json_hash(%({"questions": [], "isOther": true})))

      result.should eq(error_result("Invalid tool arguments: unknown keyword: isOther"))
    end

    it "returns an error hash for missing required keyword arguments" do
      ToolSpec::SignatureTool.new.call.should eq(error_result("Invalid tool arguments: missing keyword: questions"))
    end

    it "allows extra arguments when execute takes the rest" do
      result = ToolSpec::FlexibleTool.new.call(questions: [1], isOther: true)

      result.should eq(JSON.parse(%({"questions": [1], "extra": {"isOther": true}})))
    end

    it "re-raises unrelated ArgumentError from inside execute" do
      expect_raises(ArgumentError, "bad value provided") { ToolSpec::ManualArgumentErrorTool.new.call(questions: [] of String) }
    end

    it "returns an error hash for unknown arguments when execute takes no arguments" do
      ToolSpec::NoArgumentTool.new.call(unexpected: true)
        .should eq(error_result("Invalid tool arguments: unknown keyword: unexpected"))
      ToolSpec::NoArgumentTool.new.call.should eq("ok")
    end

    it "returns an error hash for an argument of the wrong type" do
      ToolSpec::PlainTool.new.call(query: 5).should eq(error_result("Invalid tool arguments: query must be a string"))
    end

    it "converts the arguments to the types execute declares" do
      result = ToolSpec::TypedTool.new.call(json_hash(<<-JSON))
        {"city": "Berlin", "latitude": 52, "days": 3.0, "detailed": false, "tags": ["a", "b"],
         "options": {"depth": 2}, "units": "imperial", "note": null, "id": 7, "anything": {"k": [1]}}
        JSON

      result.should eq(JSON.parse(<<-JSON))
        {"city": "Berlin", "latitude": 52.0, "days": 3, "detailed": false, "tags": ["a", "b"],
         "options": {"depth": 2}, "units": "Imperial", "limit": 5, "note": null, "id": 7, "anything": {"k": [1]}}
        JSON
    end

    it "uses the default values of the arguments the model leaves out" do
      result = ToolSpec::TypedChild.new.call(json_hash(<<-JSON))
        {"city": "Berlin", "latitude": 52.5, "days": 3, "detailed": true, "tags": [], "options": {}}
        JSON

      result.as(JSON::Any)["limit"].should eq(5)
      result.as(JSON::Any)["units"].should eq("Metric")
      result.as(JSON::Any)["id"].should eq("none")
    end

    {
      "latitude" => {"\"north\"", "latitude must be a number"},
      "days"     => {"2.5", "days must be an integer"},
      "detailed" => {"\"yes\"", "detailed must be true or false"},
      "tags"     => {"[\"a\", 1]", "tags[1] must be a string"},
      "options"  => {"{\"depth\": \"deep\"}", "options.depth must be an integer"},
      "units"    => {"\"kelvin\"", "units must be one of metric, imperial"},
      "city"     => {"null", "city must be a string"},
    }.each do |name, (value, message)|
      it "reports #{name} given as #{value}" do
        arguments = json_hash(<<-JSON)
          {"city": "Berlin", "latitude": 52.5, "days": 3, "detailed": true, "tags": [], "options": {}}
          JSON
        arguments[name] = JSON.parse(value)

        ToolSpec::TypedTool.new.call(arguments).should eq(error_result("Invalid tool arguments: #{message}"))
      end
    end

    context "with a tool_call argument" do
      tool_call = CrystalLLM::ToolCall.new(id: "call_1", name: "audited", arguments: {"query" => JSON::Any.new("ruby")})

      it "passes the current ToolCall to tools that declare tool_call" do
        result = ToolSpec::AuditedTool.new.call(query: "ruby", tool_call: tool_call)

        result.should eq(JSON.parse(%({"query": "ruby", "tool_call_id": "call_1"})))
      end

      it "does not pass the ToolCall to tools that do not declare it" do
        ToolSpec::PlainTool.new.call(query: "ruby", tool_call: tool_call).should eq("ruby")
      end

      it "stays callable without a tool call" do
        ToolSpec::AuditedTool.new.call(query: "ruby")
          .should eq(JSON.parse(%({"query": "ruby", "tool_call_id": null})))
      end

      it "rejects tool_call as a model-provided argument" do
        arguments = json_hash(%({"query": "ruby", "tool_call": "spoofed"}))

        ToolSpec::AuditedTool.new.call(arguments, tool_call: tool_call)
          .should eq(error_result("Invalid tool arguments: unknown keyword: tool_call"))
      end

      it "keeps tool_call out of the inferred argument schema" do
        schema = ToolSpec::AuditedTool.new.parameters_schema.not_nil!

        schema["properties"].as_h.keys.should eq(["query"])
        schema["required"].should eq(["query"])
      end
    end
  end

  describe "#parameters_schema" do
    it "infers flat string parameters from untyped execute arguments" do
      ToolSpec::InferredSignatureTool.new.parameters_schema.should eq(json_hash(<<-JSON))
        {"type": "object",
         "properties": {"query": {"type": "string"}, "limit": {"type": "string"}},
         "required": ["query"], "additionalProperties": false, "strict": true}
        JSON
    end

    it "infers the types of typed execute arguments" do
      schema = ToolSpec::TypedTool.new.parameters_schema.not_nil!

      schema["properties"].should eq(JSON.parse(<<-JSON))
        {"city": {"type": "string"}, "latitude": {"type": "number"}, "days": {"type": "integer"},
         "detailed": {"type": "boolean"}, "tags": {"type": "array", "items": {"type": "string"}},
         "options": {"type": "object"}, "units": {"type": "string", "enum": ["metric", "imperial"]},
         "limit": {"type": "integer"}, "note": {"type": "string"},
         "id": {"anyOf": [{"type": "integer"}, {"type": "string"}]}, "anything": {"type": "string"}}
        JSON
      schema["required"].should eq(%w[city latitude days detailed tags options])
    end

    it "infers the same schema for a subclass that inherits execute" do
      ToolSpec::TypedChild.new.parameters_schema.should eq(ToolSpec::TypedTool.new.parameters_schema)
    end

    it "uses an empty object schema for tools without arguments" do
      ToolSpec::NoArgumentTool.new.parameters_schema.should eq(json_hash(<<-JSON))
        {"type": "object", "properties": {}, "required": [], "additionalProperties": false, "strict": true}
        JSON
    end

    it "keeps explicit parameter declarations authoritative" do
      ToolSpec::ExplicitParamTool.new.parameters_schema.should eq(json_hash(<<-JSON))
        {"type": "object", "properties": {"query": {"type": "string", "description": "Search query"}},
         "required": ["query"], "additionalProperties": false, "strict": true}
        JSON
    end

    it "gives a declared parameter the type of its execute argument unless it declares one" do
      ToolSpec::DeclaredTypedTool.new.parameters_schema.not_nil!["properties"].should eq(JSON.parse(<<-JSON))
        {"count": {"type": "integer", "description": "How many"},
         "label": {"type": "integer", "description": "Declared with a type of its own"}}
        JSON
    end

    it "drops the schema dialect and auto-generated title providers have no use for" do
      schema = ToolSpec::SchemaMetadataTool.new.parameters_schema.not_nil!

      schema.has_key?("$schema").should be_false
      schema.has_key?("title").should be_false
      schema.dig("properties", "window", "description").should eq("Time window to schedule")
      schema["required"].should eq(["window"])
    end

    it "is built once" do
      tool = ToolSpec::SchemaMetadataTool.new

      tool.parameters_schema.should be(tool.parameters_schema)
    end
  end

  describe ".result" do
    it "keeps text, attachments, and search results as they are" do
      attachment = ToolSpec.attachment
      results = CrystalLLM::SearchResults.new(title: "A", text: "found")

      CrystalLLM::Tool.result("text").should eq("text")
      CrystalLLM::Tool.result(attachment).should be(attachment)
      CrystalLLM::Tool.result(results).should be(results)
    end

    it "turns structured data into JSON" do
      CrystalLLM::Tool.result({error: "nope"}).should eq(JSON.parse(%({"error": "nope"})))
      CrystalLLM::Tool.result([1, :two, nil]).should eq(JSON.parse(%([1, "two", null])))
      CrystalLLM::Tool.result(nil).should eq(JSON::Any.new(nil))
      CrystalLLM::Tool.result(42).should eq(JSON::Any.new(42_i64))
    end

    it "keeps the parts of an Array that holds an attachment, flattened and without nils" do
      attachment = ToolSpec.attachment

      CrystalLLM::Tool.result(["here", [attachment, nil]]).should eq([JSON::Any.new("here"), attachment])
    end

    it "is what execute's return value goes through" do
      ToolSpec::SearchTool.new.call.should be_a(CrystalLLM::SearchResults)
      ToolSpec::AttachmentTool.new.call.as(Array).size.should eq(2)
    end
  end

  describe ".split_result" do
    it "stringifies a result that is neither text nor structured data" do
      CrystalLLM::Tool.split_result(42).should eq({"42", [] of CrystalLLM::Attachment})
      CrystalLLM::Tool.split_result(nil).should eq({"", [] of CrystalLLM::Attachment})
      CrystalLLM::Tool.split_result("text").should eq({"text", [] of CrystalLLM::Attachment})
    end

    it "serializes structured results as JSON" do
      CrystalLLM::Tool.split_result({ok: true}).should eq({"{\"ok\":true}", [] of CrystalLLM::Attachment})
      CrystalLLM::Tool.split_result([1, 2]).should eq({"[1,2]", [] of CrystalLLM::Attachment})
      CrystalLLM::Tool.split_result(CrystalLLM::SearchResults.new(title: "A", text: "found"))[0]
        .should contain(%("search_results"))
    end

    it "adds no nesting limit" do
      deep = (1..150).reduce(%("leaf")) { |inner, _| %({"level":#{inner}}) }
      parsed = JSON.parse(deep)

      CrystalLLM::Tool.split_result(parsed)[0].should eq(deep)
      CrystalLLM::Tool.split_result(ToolSpec::Report.new(parsed))[0].should eq(%({"data":#{deep}}))
    end

    it "keeps &, < and > as the tool wrote them" do
      result = {link: "/invoices?number=42&format=pdf", xml: "<number>42</number>"}

      CrystalLLM::Tool.split_result(result)[0]
        .should eq(%({"link":"/invoices?number=42&format=pdf","xml":"<number>42</number>"}))
      CrystalLLM::Tool.split_result([{name: "Tom & Jerry"}])[0].should eq(%([{"name":"Tom & Jerry"}]))
    end

    it "converts times and serializable values, also nested in each other" do
      result = {at: Time.utc(2026, 11, 25, 13), price: ToolSpec::Money.new(1050)}

      CrystalLLM::Tool.split_result(result)[0]
        .should eq(%({"at":"2026-11-25T13:00:00.000Z","price":{"cents":1050}}))
      CrystalLLM::Tool.split_result({invoice: {issued_at: Time.utc(2026, 11, 1, 10)}})[0]
        .should eq(%({"invoice":{"issued_at":"2026-11-01T10:00:00.000Z"}}))
    end

    it "keeps the search results shape" do
      results = CrystalLLM::SearchResults.new({title: "Tom & Jerry", text: "<p>Cartoon</p>"})

      CrystalLLM::Tool.split_result(results)[0]
        .should eq(%({"search_results":[{"title":"Tom & Jerry","text":"<p>Cartoon</p>"}]}))
    end

    it "splits an attachment out of a mixed result" do
      attachment = ToolSpec.attachment

      CrystalLLM::Tool.split_result(["here it is", attachment]).should eq({"here it is", [attachment]})
      CrystalLLM::Tool.split_result(["one", attachment, "two"]).should eq({"one\n\ntwo", [attachment]})
    end

    it "returns a lone attachment with empty text" do
      attachment = ToolSpec.attachment

      CrystalLLM::Tool.split_result(attachment).should eq({"", [attachment]})
    end

    it "rejects a mixed result carrying anything but text and attachments" do
      expect_raises(ArgumentError, /can only contain Strings and CrystalLLM::Attachments/) do
        CrystalLLM::Tool.split_result([ToolSpec.attachment, 42])
      end
    end

    it "splits what a halted call ended the turn with" do
      halt = CrystalLLM::Tool::Halt.new("stopped")

      CrystalLLM::Tool.split_result(halt).should eq({"stopped", [] of CrystalLLM::Attachment})
    end
  end

  describe "#execute" do
    it "tells subclasses to implement it" do
      expect_raises(NotImplementedError, /must implement #execute/) { ToolSpec::SampleTool.new.execute }
      expect_raises(NotImplementedError, /must implement #execute/) { ToolSpec::SampleTool.new.call }
    end
  end

  describe "#halt" do
    it "ends the call with a result that ends the turn" do
      result = ToolSpec::HaltingTool.new.call(category: "billing")

      result.should eq(CrystalLLM::Tool::Halt.new("Filed as billing"))
      result.as(CrystalLLM::Tool::Halt).content.should eq("Filed as billing")
    end

    it "normalizes the result it ends with" do
      ToolSpec::HaltingTool.new.call(category: "data").as(CrystalLLM::Tool::Halt).content
        .should eq(JSON.parse(%({"category": "data"})))
    end

    it "leaves a call that does not halt alone" do
      ToolSpec::HaltingTool.new.call(category: "sales").should eq("Routed sales")
    end

    it "is caught by Tool.halting" do
      tool = ToolSpec::HaltingTool.new

      CrystalLLM::Tool.halting { tool.halt("stopped") }.should eq(CrystalLLM::Tool::Halt.new("stopped"))
      CrystalLLM::Tool.halting { "ran" }.should eq("ran")
      expect_raises(CrystalLLM::Tool::HaltSignal) { tool.halt }
    end
  end

  describe "#progress" do
    it "reports nowhere outside a chat" do
      ToolSpec::ReportingTool.new.call.should eq("done")
    end

    it "reports to whoever listens" do
      reports = [] of CrystalLLM::Progress

      CrystalLLM::Support::ProgressReporter.listen(->(progress : CrystalLLM::Progress) { reports << progress; nil }) do
        ToolSpec::ReportingTool.new.call
      end

      reports.map(&.message).should eq(["Working"])
      reports.first.fraction.should eq(0.5)
    end
  end

  # Crystal-only: ruby_llm's tool_spec.rb has no Task examples; these cover
  # `#resume`, `#task`, and the task branch of `#resume_call` outside a chat
  # (spec/chat_tasks_spec.cr has them through a chat).
  describe "#resume_call" do
    it "raises for a call that paused on a Task when the tool does not implement resume" do
      state = json_hash(%({"task": {"status": "working"}}))

      expect_raises(NotImplementedError, /must implement #resume/) do
        ToolSpec::PlainTool.new.resume_call(state, json_hash(%({"query": "x"})), tool_call: nil)
      end
    end

    it "hands the task its #task loads back to #resume, with the call's arguments" do
      tool = ToolSpec::SigningTool.new
      paused = tool.call(json_hash(%({"contract": "c1"}))).as(CrystalLLM::Task)
      call = CrystalLLM::ToolCall.new(id: "call_1", name: "signing")

      tool.resume_call(paused.to_h, json_hash(%({"contract": "c1"})), tool_call: call)
        .as(CrystalLLM::Task).tool_call.should be(call)
      signed = CrystalLLM::Task.new(status: :input_required, data: {"signed" => true}).to_h
      tool.resume_call(signed, json_hash(%({"contract": "c1"})), tool_call: call)
        .should eq("Signed c1 (ToolSpec::SavedTask)")
    end

    it "loads a plain Task unless the tool overrides #task" do
      state = CrystalLLM::Task.new(status: :working, data: {"run" => 1}).to_h

      task = ToolSpec::PlainTool.new.task(state)

      task.class.should eq(CrystalLLM::Task)
      task.data.should eq(json_hash(%({"run": 1})))
    end
  end

  describe CrystalLLM::Tool::Flattened do
    it "answers as the tool under its qualified name, without a namespace" do
      tool = ToolSpec::Crm.new
      flattened = CrystalLLM::Tool::Flattened.wrap(tool)

      flattened.name.should eq("crm_tool_spec--crm")
      flattened.namespace.should be_nil
      flattened.qualified_name.should eq("crm_tool_spec--crm")
      flattened.as(CrystalLLM::Tool::Flattened).tool.should be(tool)
    end

    it "forwards the rest of the tool's surface" do
      tool = ToolSpec::Crm.new
      flattened = CrystalLLM::Tool::Flattened.wrap(tool)

      flattened.description.should eq("Customer records")
      flattened.namespace_description.should eq("Customer records and orders")
      flattened.parameters_schema.should eq(tool.parameters_schema)
      flattened.declared_parameters.should be(tool.declared_parameters)
      flattened.provider_options.should eq(tool.provider_options)
      flattened.requires_approval?.should be_true
      flattened.approval_resolver.should be_nil
      flattened.exclusive?.should be_true
      flattened.inline_limit.should be_nil
      flattened.max_run_time.should be_nil
      flattened.deferred?.should be_false
      flattened.call(id: "7").should eq("customer 7")
      flattened.call(json_hash(%({"id": 7}))).should eq(error_result("Invalid tool arguments: id must be a string"))
      flattened.resume_call(json_hash(%({"requests": []})), json_hash(%({"id": "8"})), tool_call: nil)
        .should eq("customer 8")
      flattened.execute_signature.required_keywords.should eq(["id"])
      expect_raises(KeyError) { flattened.rescue_with_handler(KeyError.new("unhandled")) }
    end

    it "defers the tool it wraps" do
      tool = ToolSpec::Crm.new
      flattened = CrystalLLM::Tool::Flattened.wrap(tool)

      flattened.defer.should be(flattened)
      tool.deferred?.should be_true
      flattened.deferred?.should be_true
    end

    it "keeps a deferred tool deferred" do
      tool = ToolSpec::Crm.new
      wrapped = CrystalLLM::Tool::Flattened.wrap(CrystalLLM::Tool::Deferred.new(tool))

      wrapped.should be_a(CrystalLLM::Tool::Deferred)
      wrapped.name.should eq("crm_tool_spec--crm")
      wrapped.namespace.should be_nil
      wrapped.as(CrystalLLM::Tool::Deferred).tool.as(CrystalLLM::Tool::Flattened).tool.should be(tool)
    end
  end

  describe CrystalLLM::Tool::Deferred do
    it "answers as the tool it wraps" do
      tool = ToolSpec::Crm.new
      deferred = CrystalLLM::Tool::Deferred.new(tool)

      deferred.name.should eq(tool.name)
      deferred.namespace.should eq("crm")
      deferred.qualified_name.should eq(tool.qualified_name)
      deferred.call(id: "7").should eq("customer 7")
    end
  end

  describe CrystalLLM::Tool::SchemaDefinition do
    describe ".from_parameters" do
      it "returns nothing without parameters" do
        CrystalLLM::Tool::SchemaDefinition.from_parameters(nil).should be_nil
        CrystalLLM::Tool::SchemaDefinition.from_parameters({} of String => CrystalLLM::Parameter).should be_nil
      end

      it "gives array parameters a default item type" do
        parameters = {"tags" => CrystalLLM::Parameter.new(:tags, type: "array")}
        schema = CrystalLLM::Tool::SchemaDefinition.from_parameters(parameters).not_nil!.json_schema.not_nil!

        schema["properties"]["tags"].should eq(JSON.parse(%({"type": "array", "items": {"type": "string"}})))
      end

      it "builds an empty object schema when asked to" do
        empty = {} of String => CrystalLLM::Parameter
        schema = CrystalLLM::Tool::SchemaDefinition.from_parameters(empty, allow_empty: true).not_nil!.json_schema

        schema.not_nil!["properties"].as_h.should be_empty
      end
    end

    describe ".map_type" do
      {
        "integer"       => "integer",
        "int"           => "integer",
        "number"        => "number",
        "float"         => "number",
        "double"        => "number",
        "boolean"       => "boolean",
        "array"         => "array",
        "object"        => "object",
        "anything else" => "string",
      }.each do |declared, expected|
        it "maps #{declared} to #{expected}" do
          CrystalLLM::Tool::SchemaDefinition.map_type(declared).should eq(expected)
        end
      end
    end

    describe "#json_schema" do
      it "returns nothing when neither a schema nor a block was given" do
        CrystalLLM::Tool::SchemaDefinition.new.json_schema.should be_nil
      end

      it "unwraps a schema object that knows how to describe itself" do
        schema = ToolSpec::Envelope.new

        CrystalLLM::Tool::SchemaDefinition.new(schema: schema).json_schema.should eq(
          json_hash(%({"type": "object", "properties": {"a": {"type": "string"}}})))
      end

      it "instantiates a schema class" do
        CrystalLLM::Tool::SchemaDefinition.new(schema: ToolSpec::PersonSchema).json_schema.not_nil!["type"]
          .should eq("object")
      end

      it "reads a schema instance" do
        schema = CrystalLLM::Schema.build { string :city }

        CrystalLLM::Tool::SchemaDefinition.new(schema: schema).json_schema.not_nil!["required"].should eq(["city"])
      end

      it "returns nothing for a schema it cannot read" do
        CrystalLLM::Tool::SchemaDefinition.new(schema: 42).json_schema.should be_nil
      end

      it "builds from a block" do
        definition = CrystalLLM::Tool::SchemaDefinition.new { string :city }

        definition.json_schema.not_nil!["properties"].as_h.has_key?("city").should be_true
      end

      it "copies a schema Hash" do
        schema = json_hash(%({"type": "object", "properties": {"a": {"type": "string"}}}))
        definition = CrystalLLM::Tool::SchemaDefinition.new(schema: schema)

        definition.json_schema.should eq(schema)
        definition.json_schema.should_not be(schema)
      end
    end

    describe "#present?" do
      it "is true only with a schema or a block" do
        CrystalLLM::Tool::SchemaDefinition.new.present?.should be_false
        CrystalLLM::Tool::SchemaDefinition.new(schema: {type: "object"}).present?.should be_true
        CrystalLLM::Tool::SchemaDefinition.new { }.present?.should be_true
      end
    end
  end
end

describe CrystalLLM::DynamicTool do
  it "is a tool built while the program runs" do
    tool = CrystalLLM::DynamicTool.new("search", "Searches the web",
      {type: "object", properties: {q: {type: "string"}}, required: ["q"]}) do |arguments|
      {found: arguments["q"]}
    end

    tool.name.should eq("search")
    tool.qualified_name.should eq("search")
    tool.description.should eq("Searches the web")
    tool.parameters_schema.not_nil!["required"].should eq(["q"])
    tool.call(q: "crystal").should eq(JSON.parse(%({"found": "crystal"})))
    tool.as(CrystalLLM::Tool).call(json_hash(%({"q": "ruby"}))).should eq(JSON.parse(%({"found": "ruby"})))
  end

  it "has an empty schema without one, and can ask and halt" do
    asking = CrystalLLM::DynamicTool.new("ask") { |_arguments| "plain" }
    halting = CrystalLLM::DynamicTool.new("stop") { |_arguments| raise CrystalLLM::Tool::HaltSignal.new(CrystalLLM::Tool::Halt.new("stopped")) }

    asking.parameters_schema.not_nil!["properties"].as_h.should be_empty
    asking.description.should be_nil
    asking.call.should eq("plain")
    halting.call.should eq(CrystalLLM::Tool::Halt.new("stopped"))
  end
end

module ToolSpec
  # An object that describes itself the way a schema library's does.
  class Envelope
    def to_json_schema
      {schema: {type: "object", properties: {a: {type: "string"}}}}
    end
  end
end
