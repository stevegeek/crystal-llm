# ported from spec/ruby_llm/chat_output_validation_spec.rb @ ruby_llm 2.3.0
# Validators are Procs over a JSON::Any and classes built from a
# Hash(String, JSON::Any); `PersonErrors` stands in for the errors of an
# Active Model object, and Booking for an Active Model class.
#
# Not ported, since they do not compile in Crystal: "rejects a validator that
# is neither a class nor responds to call", and "rejects a schema given both
# ways" for a chat and for an agent. "keeps the schema, validator and retries
# it had when an option is rejected" rejects the retries only.

require "./spec_helper"
require "../src/crystal_llm/test_helper"

module ChatOutputValidationSpec
  module Helpers
    include CrystalLLM::TestHelper
    extend self
  end

  MODEL  = "claude-haiku-4-5"
  SCHEMA = {type: "object", properties: {name: {type: "string"}, age: {type: "integer"}},
            required: %w[name age], additionalProperties: false}
  CHILD = %({"name":"Alice","age":12})
  ADULT = %({"name":"Alice","age":30})

  def self.age(person : JSON::Any) : Int64
    person["age"].as_i64
  end

  def self.adult(person : JSON::Any) : String?
    "Age must be at least 18" if age(person) < 18
  end

  def self.adult : Proc(JSON::Any, String?)
    ->adult(JSON::Any)
  end

  def self.chat : CrystalLLM::Chat
    CrystalLLM::Provider.register(:anthropic, CrystalLLM::Providers::Anthropic)
    CrystalLLM.chat(model: MODEL, provider: :anthropic, assume_model_exists: true)
  end

  def self.roles(chat) : Array(String)
    chat.messages.map(&.role)
  end

  record PersonErrors, full_messages : Array(String)

  class Lookup < CrystalLLM::Tool
    description "Looks up a person"

    def execute
      "Alice is 30"
    end
  end

  class ApprovedLookup < CrystalLLM::Tool
    description "Looks up a person"
    requires_approval

    def self.tool_name : String
      "lookup"
    end

    def execute
      "Alice is 30"
    end
  end

  class HaltingLookup < CrystalLLM::Tool
    description "Looks up a person"

    def self.tool_name : String
      "lookup"
    end

    def execute
      halt("Alice is 30")
    end
  end

  class Person
    getter errors = [] of String

    def initialize(attributes : Hash(String, JSON::Any))
      @age = attributes["age"].as_i64.as(Int64)
    end

    def valid? : Bool
      @errors = @age < 18 ? ["Age must be at least 18"] : [] of String
      @errors.empty?
    end
  end

  class LenientPerson
    def initialize(attributes : Hash(String, JSON::Any))
    end

    def valid? : Bool
      true
    end

    def errors : Array(String)
      ["Left over"]
    end
  end

  class Callable
    def self.call(person : JSON::Any) : String?
      "Too young" if ChatOutputValidationSpec.age(person) < 18
    end
  end

  class UnknownAttributeError < Exception; end

  class Booking
    getter errors = PersonErrors.new([] of String)

    @name : String
    @age : Int64

    def initialize(attributes : Hash(String, JSON::Any))
      unknown = attributes.keys - %w[name age]
      raise UnknownAttributeError.new(unknown.first) unless unknown.empty?

      @name = attributes["name"].as_s
      @age = attributes["age"].as_i64
    end

    def valid? : Bool
      messages = [] of String
      messages << "Name can't be blank" if @name.blank?
      messages << "Age must be at least 18" if @age < 18
      @errors = PersonErrors.new(messages)
      messages.empty?
    end
  end

  AGE_SCHEMA = {type: "object", properties: {age: {type: "integer"}}}

  class MinAgeAgent < CrystalLLM::Agent
    model "claude-haiku-4-5", provider: :anthropic
    inputs min_age : Int32
    schema(ChatOutputValidationSpec::AGE_SCHEMA, retries: 2, validate: ->(person : JSON::Any) {
      "Age must be at least #{min_age}" if person["age"].as_i < min_age
    })
  end

  class CallableAgent < MinAgeAgent
    schema validate: Callable, retries: 0
  end

  class HelperAgent < MinAgeAgent
    schema validate: ->(person : JSON::Any) { age_errors(person) }

    def age_errors(person : JSON::Any) : String?
      "Age must be at least #{min_age}" if person["age"].as_i < min_age
    end
  end

  class PersonAgent < MinAgeAgent
    schema validate: Person, retries: 2
  end

  class FewerRetriesAgent < MinAgeAgent
    schema retries: 0
  end

  class KeywordAgent < CrystalLLM::Agent
    schema type: "object", properties: {age: {type: "integer"}}
  end

  class AlwaysWrongAgent < MinAgeAgent
    schema validate: ->(_person : JSON::Any) { "Always wrong" }, retries: 0
  end
end

private alias Validation = ChatOutputValidationSpec
private alias Replies = ChatOutputValidationSpec::Helpers

describe CrystalLLM::Chat do
  describe "#with_schema with validate:" do
    it "returns an answer that passes on the first attempt" do
      Replies.stub_replies Validation::ADULT
      chat = Validation.chat

      reply = chat.with_schema(Validation::SCHEMA, validate: Validation.adult).ask("Generate an adult")

      reply.parsed.should eq({"name" => "Alice", "age" => 30})
      Validation.roles(chat).should eq(%w[user assistant])
    end

    it "sends the errors back and returns the corrected answer" do
      Replies.stub_replies Validation::CHILD, Validation::ADULT
      chat = Validation.chat

      reply = chat.with_schema(Validation::SCHEMA, validate: Validation.adult).ask("Generate an adult")

      reply.parsed.not_nil!["age"].should eq(30)
      Validation.roles(chat).should eq(%w[user assistant user assistant])
      chat.messages[2].content.to_s.should contain("- Age must be at least 18")
    end

    it "counts every attempt in the chat cost" do
      Replies.stub_replies Validation::CHILD, Validation::ADULT, cost: 0.25
      chat = Validation.chat

      chat.with_schema(Validation::SCHEMA, validate: Validation.adult).ask("Generate an adult")

      chat.cost.total.should eq(0.5)
    end

    it "counts every attempt toward the cost limit and checks it before each retry" do
      Replies.stub_replies Validation::CHILD, cost: 0.25
      chat = Validation.chat.with_tool_options(cost: 0.5)
        .with_schema(Validation::SCHEMA, validate: Validation.adult, retries: 5)

      expect_raises(CrystalLLM::CostLimitError, /after spending \$0\.5/) { chat.ask("Generate") }
      Validation.roles(chat).should eq(%w[user assistant user assistant])
    end

    it "raises OutputValidationError with the errors and the last answer once the retries are spent" do
      Replies.stub_replies Validation::CHILD
      chat = Validation.chat.with_schema(Validation::SCHEMA, validate: Validation.adult, retries: 2)

      error = expect_raises(CrystalLLM::OutputValidationError, /after 2 retries: Age must be at least 18/) do
        chat.ask("Generate an adult")
      end

      error.errors.should eq(["Age must be at least 18"])
      error.reply.should be(chat.messages.last)
      Validation.roles(chat).should eq(%w[user assistant user assistant user assistant])
    end

    it "says one retry in the message" do
      Replies.stub_replies Validation::CHILD
      chat = Validation.chat.with_schema(Validation::SCHEMA, validate: Validation.adult)

      expect_raises(CrystalLLM::OutputValidationError, /after 1 retry: /) { chat.ask("Generate an adult") }
    end

    it "has nothing to validate on an empty chat" do
      Replies.stub_replies "unused"

      Validation.chat.with_schema(Validation::SCHEMA, validate: Validation.adult).complete.should be_nil
    end

    it "waits for an approval before validating" do
      Replies.stub_replies Replies.tool_call(:lookup), Validation::CHILD, Validation::ADULT
      chat = Validation.chat.with_tools(Validation::ApprovedLookup)
        .with_schema(Validation::SCHEMA, validate: Validation.adult)

      chat.ask("Look up Alice")
      chat.waiting?.should be_true

      chat.approve(chat.pending_questions.first)
      chat.complete.not_nil!.parsed.not_nil!["age"].should eq(30)
    end

    it "raises without retrying when retries is 0" do
      Replies.stub_replies Validation::CHILD
      chat = Validation.chat.with_schema(Validation::SCHEMA, validate: Validation.adult, retries: 0)

      expect_raises(CrystalLLM::OutputValidationError, /after 0 retries/) { chat.ask("Generate an adult") }
      chat.messages.size.should eq(2)
    end

    it "takes an Array of errors" do
      Replies.stub_replies %({"name":"","age":12}), Validation::ADULT
      validator = ->(person : JSON::Any) do
        [person["name"].as_s.empty? ? "Name is blank" : nil, Validation.age(person) < 18 ? "Age is low" : nil]
      end
      chat = Validation.chat

      chat.with_schema(Validation::SCHEMA, validate: validator).ask("Generate an adult")

      chat.messages[2].content.to_s.should contain("- Name is blank\n- Age is low")
    end

    it "takes errors that respond to full_messages" do
      Replies.stub_replies Validation::CHILD, Validation::ADULT
      errors = Validation::PersonErrors.new(["Age must be at least 18"])
      chat = Validation.chat

      chat.with_schema(Validation::SCHEMA, validate: ->(person : JSON::Any) { Validation.age(person) < 18 ? errors : nil })
        .ask("Generate an adult")

      chat.messages[2].content.to_s.should contain("- Age must be at least 18")
    end

    it "retries an answer that is not valid JSON without calling the validator" do
      Replies.stub_replies "Sure! Here is a person.", Validation::ADULT
      calls = 0
      validator = ->(_person : JSON::Any) do
        calls += 1
        nil
      end
      chat = Validation.chat

      chat.with_schema(Validation::SCHEMA, validate: validator).ask("Generate an adult")

      chat.messages[2].content.to_s.should contain("- The answer is not valid JSON.")
      calls.should eq(1)
    end

    it "retries an empty answer" do
      Replies.stub_replies "", Validation::ADULT
      chat = Validation.chat

      reply = chat.with_schema(Validation::SCHEMA, validate: Validation.adult).ask("Generate an adult")

      chat.messages[2].content.to_s.should contain("- The answer is empty.")
      reply.parsed.not_nil!["age"].should eq(30)
    end

    it "streams every attempt to the block" do
      Replies.stub_replies Validation::CHILD, Validation::ADULT
      indexes = [] of Int32?

      Validation.chat.with_schema(Validation::SCHEMA, validate: Validation.adult)
        .ask("Generate an adult") { |chunk| indexes << chunk.index }

      indexes.count(0).should eq(2)
    end

    it "parses each streamed attempt on its own" do
      Replies.stub_replies Validation::CHILD, Validation::ADULT
      chunks = [] of CrystalLLM::Chunk

      Validation.chat.with_schema(Validation::SCHEMA, validate: Validation.adult)
        .ask("Generate an adult") { |chunk| chunks << chunk }

      attempts = chunks.slice_when { |_, later| later.index == 0 }.map(&.last.parsed).to_a
      attempts.should eq([{"name" => "Alice", "age" => 12}, {"name" => "Alice", "age" => 30}])
    end

    it "validates the answer after the tool round" do
      Replies.stub_replies Replies.tool_call(:lookup), Validation::CHILD, Validation::ADULT
      chat = Validation.chat.with_tools(Validation::Lookup)

      reply = chat.with_schema(Validation::SCHEMA, validate: Validation.adult).ask("Look up Alice")

      reply.parsed.not_nil!["age"].should eq(30)
      Validation.roles(chat).should eq(%w[user assistant tool assistant user assistant])
    end

    it "keeps messages that do not steer queued while it retries" do
      Replies.stub_replies Validation::CHILD, Validation::ADULT
      chat = Validation.chat
      validator = ->(person : JSON::Any) do
        chat.queue("And then a poem", steer: false) if chat.queued_messages.empty? && Validation.age(person) < 18
        Validation.adult(person)
      end

      chat.with_schema(Validation::SCHEMA, validate: validator).ask("Generate an adult")

      chat.queued_messages.map(&.content).should eq(["And then a poem"])
    end

    it "raises without spending a retry when the errors never join the conversation" do
      Replies.stub_replies Validation::CHILD
      calls = 0
      chat = Validation.chat
      chat.around_join { |_queued, _join| nil }
      validator = ->(person : JSON::Any) do
        calls += 1
        Validation.adult(person)
      end
      chat.with_schema(Validation::SCHEMA, validate: validator, retries: 2)

      expect_raises(CrystalLLM::OutputValidationError, /after 0 retries/) { chat.ask("Generate an adult") }
      chat.messages.size.should eq(2)
      calls.should eq(1)
    end

    it "keeps counting retries across a pause for an approval" do
      Replies.stub_replies Validation::CHILD, Replies.tool_call(:lookup), Validation::CHILD
      chat = Validation.chat.with_tools(Validation::ApprovedLookup)
        .with_schema(Validation::SCHEMA, validate: Validation.adult)

      chat.ask("Generate an adult")
      chat.waiting?.should be_true

      chat.approve(chat.pending_questions.first)
      expect_raises(CrystalLLM::OutputValidationError, /after 1 retry/) { chat.complete }
      Validation.roles(chat).count("user").should eq(2)
    end

    it "keeps counting retries when steering joins beside the errors" do
      Replies.stub_replies Validation::CHILD
      chat = Validation.chat
      validator = ->(person : JSON::Any) do
        chat.queue("Use her passport")
        Validation.adult(person)
      end
      chat.with_schema(Validation::SCHEMA, validate: validator, retries: 2)

      expect_raises(CrystalLLM::OutputValidationError, /after 2 retries/) { chat.ask("Generate an adult") }
      Validation.roles(chat).count("assistant").should eq(3)
    end

    it "keeps counting retries when steering joins after a tool round" do
      Replies.stub_replies Validation::CHILD, Replies.tool_call(:lookup), Validation::CHILD
      chat = Validation.chat.with_tools(Validation::Lookup)
        .with_schema(Validation::SCHEMA, validate: Validation.adult)
      chat.after_tool_result { |_result| chat.queue("Use her passport"); nil }

      expect_raises(CrystalLLM::OutputValidationError, /after 1 retry/) { chat.ask("Generate an adult") }
      Validation.roles(chat).count("user").should eq(3)
    end

    it "raises once the errors are withdrawn while other steering joins" do
      Replies.stub_replies Validation::CHILD
      chat = Validation.chat
      chat.around_join { |queued, join| join.call if queued.content == "Use her passport" }
      validator = ->(person : JSON::Any) do
        chat.queue("Use her passport")
        Validation.adult(person)
      end
      chat.with_schema(Validation::SCHEMA, validate: validator, retries: 2)

      expect_raises(CrystalLLM::OutputValidationError, /after 0 retries/) { chat.ask("Generate an adult") }
      Validation.roles(chat).count("assistant").should eq(2)
    end

    it "gives the question after a halted tool its own retries" do
      Replies.stub_replies Validation::CHILD, Replies.tool_call(:lookup), Validation::CHILD, Validation::ADULT
      chat = Validation.chat.with_tools(Validation::HaltingLookup)
        .with_schema(Validation::SCHEMA, validate: Validation.adult)
      chat.ask("Generate an adult")

      chat.ask("Generate her again").parsed.not_nil!["age"].should eq(30)
    end

    it "raises CancelledError for a cancel during the answer instead of validating it" do
      Replies.stub_replies Validation::CHILD, Validation::ADULT
      calls = 0
      cancel_once = true
      chat = Validation.chat
      chat.after_message do |message|
        if message.role == "assistant" && cancel_once
          cancel_once = false
          chat.cancel
        end
      end
      validator = ->(person : JSON::Any) do
        calls += 1
        Validation.adult(person)
      end
      chat.with_schema(Validation::SCHEMA, validate: validator, retries: 0)

      expect_raises(CrystalLLM::CancelledError) { chat.ask("Generate an adult") }
      calls.should eq(0)
      chat.ask("Try again").parsed.not_nil!["age"].should eq(30)
    end

    it "leaves an earlier answer alone on a later complete" do
      Replies.stub_replies Validation::CHILD
      chat = Validation.chat
      chat.ask("Generate a child")
      chat.with_schema(Validation::SCHEMA, validate: Validation.adult)

      chat.complete.not_nil!.parsed.not_nil!["age"].should eq(12)
      chat.messages.size.should eq(2)
    end

    it "stops validating once the schema is set without a validator" do
      Replies.stub_replies Validation::CHILD

      reply = Validation.chat.with_schema(Validation::SCHEMA, validate: Validation.adult)
        .with_schema(Validation::SCHEMA).ask("Generate a child")

      reply.parsed.not_nil!["age"].should eq(12)
    end

    it "drops the validator with the schema" do
      Replies.stub_replies "Plain text"

      Validation.chat.with_schema(Validation::SCHEMA, validate: Validation.adult).with_schema(nil)
        .ask("Hi").content.should eq("Plain text")
    end

    it "keeps the schema, validator and retries it had when an option is rejected" do
      Replies.stub_replies Validation::CHILD
      chat = Validation.chat.with_schema(Validation::SCHEMA, validate: Validation.adult, retries: 0)

      expect_raises(ArgumentError) { chat.with_schema({type: "object"}, retries: -1) }

      chat.schema.not_nil!["schema"].should eq(JSON.parse(Validation::SCHEMA.to_json))
      expect_raises(CrystalLLM::OutputValidationError, /after 0 retries/) { chat.ask("Generate an adult") }
    end

    it "still takes a JSON Schema written as keywords" do
      Replies.stub_replies Validation::CHILD, Validation::ADULT
      chat = Validation.chat

      chat.with_schema(type: "object", properties: {age: {type: "integer"}}, validate: Validation.adult)

      chat.schema.not_nil!["schema"].should eq(JSON.parse(Validation::AGE_SCHEMA.to_json))
      chat.ask("Generate an adult").parsed.not_nil!["age"].should eq(30)
      chat.with_schema.schema.should be_nil
    end

    it "rejects negative retries" do
      Replies.stub_replies "unused"

      expect_raises(ArgumentError, /0 or more/) do
        Validation.chat.with_schema(Validation::SCHEMA, validate: Validation.adult, retries: -1)
      end
    end
  end

  describe "#with_schema with validate: as a class" do
    it "returns an answer whose instance is valid" do
      Replies.stub_replies Validation::ADULT
      chat = Validation.chat

      reply = chat.with_schema(Validation::SCHEMA, validate: Validation::Person).ask("Generate an adult")

      reply.parsed.not_nil!["age"].should eq(30)
      Validation.roles(chat).should eq(%w[user assistant])
    end

    it "sends the errors of an invalid instance back and returns the corrected answer" do
      Replies.stub_replies Validation::CHILD, Validation::ADULT
      chat = Validation.chat

      reply = chat.with_schema(Validation::SCHEMA, validate: Validation::Person).ask("Generate an adult")

      reply.parsed.not_nil!["age"].should eq(30)
      chat.messages[2].content.to_s.should contain("- Age must be at least 18")
    end

    it "raises OutputValidationError with the errors once the retries are spent" do
      Replies.stub_replies Validation::CHILD
      chat = Validation.chat.with_schema(Validation::SCHEMA, validate: Validation::Person, retries: 2)

      error = expect_raises(CrystalLLM::OutputValidationError, /after 2 retries: Age must be at least 18/) do
        chat.ask("Generate an adult")
      end
      error.errors.should eq(["Age must be at least 18"])
    end

    it "ignores the errors of an instance that is valid" do
      Replies.stub_replies Validation::CHILD

      Validation.chat.with_schema(Validation::SCHEMA, validate: Validation::LenientPerson)
        .ask("Generate a child").parsed.not_nil!["age"].should eq(12)
    end

    it "retries an answer that is not a JSON object without building an instance" do
      Replies.stub_replies "[1, 2]", Validation::ADULT
      chat = Validation.chat

      reply = chat.with_schema(Validation::SCHEMA, validate: Validation::Person).ask("Generate an adult")

      chat.messages[2].content.to_s.should contain("- The answer is not a JSON object.")
      reply.parsed.not_nil!["age"].should eq(30)
    end

    it "calls a class that responds to call instead of building it" do
      Replies.stub_replies Validation::CHILD
      chat = Validation.chat.with_schema(Validation::SCHEMA, validate: Validation::Callable, retries: 0)

      expect_raises(CrystalLLM::OutputValidationError, /Too young/) { chat.ask("Generate an adult") }
    end

    context "with a class whose errors have full_messages" do
      it "sends the full messages back to the model" do
        Replies.stub_replies %({"name":"","age":12}), Validation::ADULT
        chat = Validation.chat

        reply = chat.with_schema(Validation::SCHEMA, validate: Validation::Booking).ask("Generate an adult")

        reply.parsed.not_nil!["age"].should eq(30)
        chat.messages[2].content.to_s.should contain("- Name can't be blank\n- Age must be at least 18")
      end

      it "raises the error new raises for an attribute the class does not have" do
        Replies.stub_replies %({"name":"Alice","age":30,"city":"Lisbon"})
        chat = Validation.chat.with_schema(Validation::SCHEMA, validate: Validation::Booking)

        expect_raises(Validation::UnknownAttributeError) { chat.ask("Generate an adult") }
        chat.messages.size.should eq(2)
      end
    end
  end

  describe "Agent.schema with validate:" do
    before_each { CrystalLLM::Provider.register(:anthropic, CrystalLLM::Providers::Anthropic) }

    it "runs the validator in the agent runtime" do
      Replies.stub_replies %({"age":12}), %({"age":21})

      reply = Validation::MinAgeAgent.new(min_age: 21).ask("Generate an adult")

      reply.as(CrystalLLM::Message).parsed.not_nil!["age"].should eq(21)
    end

    it "passes retries to the chat" do
      Replies.stub_replies %({"age":12})

      expect_raises(CrystalLLM::OutputValidationError, /after 2 retries: Age must be at least 21/) do
        Validation::MinAgeAgent.new(min_age: 21).ask("Generate an adult")
      end
    end

    it "calls a validator that is not a Proc as it is" do
      Replies.stub_replies %({"age":12})

      expect_raises(CrystalLLM::OutputValidationError, /Too young/) do
        Validation::CallableAgent.new(min_age: 21).ask("Generate an adult")
      end
    end

    it "runs the validator with the agent helper methods" do
      Replies.stub_replies %({"age":12}), %({"age":21})

      reply = Validation::HelperAgent.new(min_age: 21).ask("Generate an adult")

      reply.as(CrystalLLM::Message).parsed.not_nil!["age"].should eq(21)
    end

    it "runs the validator with the helpers on a chat the agent class builds" do
      Replies.stub_replies %({"age":12}), %({"age":21})

      reply = Validation::HelperAgent.chat(min_age: 21).ask("Generate an adult")

      reply.as(CrystalLLM::Message).parsed.not_nil!["age"].should eq(21)
    end

    it "takes a class and builds it with the answer" do
      Replies.stub_replies %({"age":12})

      expect_raises(CrystalLLM::OutputValidationError, /after 2 retries: Age must be at least 18/) do
        Validation::PersonAgent.new(min_age: 21).ask("Generate an adult")
      end
    end

    it "keeps an inherited validator when a subclass changes only the retries" do
      Replies.stub_replies %({"age":12})

      expect_raises(CrystalLLM::OutputValidationError, /after 0 retries: Age must be at least 21/) do
        Validation::FewerRetriesAgent.new(min_age: 21).ask("Generate an adult")
      end
    end

    it "adds validation to an inherited schema" do
      Replies.stub_replies %({"age":30})

      expect_raises(CrystalLLM::OutputValidationError, /Always wrong/) do
        Validation::AlwaysWrongAgent.new(min_age: 21).ask("Generate an adult")
      end
      Validation::AlwaysWrongAgent.schema.should eq(Validation::MinAgeAgent.schema)
    end

    it "still takes a JSON Schema written as keywords" do
      Validation::KeywordAgent.schema.should eq(JSON.parse(Validation::AGE_SCHEMA.to_json).as_h)
    end
  end
end
