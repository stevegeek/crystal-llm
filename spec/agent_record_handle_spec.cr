# Crystal-only: an agent reaches its persisted record through
# `Agent::RecordHandle`, so several record classes that include
# `Agent::ChatRecord` and share a parent with classes that do not (as
# persistence models share `Marten::DB::Model`) compile in one program. A
# stored `ChatRecord?` would merge into the parent's virtual type and look
# `to_llm` up on `Unrelated` too.

require "./spec_helper"
require "./support/chat_helpers"

module AgentRecordHandleSpec
  # Stands in for a persistence library's model base class.
  abstract class FakeModel
    getter id : Int64?
  end

  # A model that is not a chat.
  class Unrelated < FakeModel
  end

  # What both records keep. A module, so that the records' nearest common
  # parent is `FakeModel`, which `Unrelated` also extends.
  module MemoryRecord
    getter model_id : String?
    getter provider : String?
    getter protocol : String?
    getter assume_model_exists = false
    getter instructions = [] of {String, Bool | Hash(String, JSON::Any)}
    @chat : CrystalLLM::Chat? = nil

    def initialize(@model_id : String?, @provider : String?, @protocol : String? = nil, @id : Int64? = nil)
    end

    def persisted? : Bool
      !@id.nil?
    end

    def protocol=(protocol : String?)
      @protocol = protocol
    end

    def assume_model_exists=(value : Bool)
      @assume_model_exists = value
    end

    def to_llm : CrystalLLM::Chat
      @chat ||= begin
        chat = CrystalLLM.chat(model: model_id, provider: provider, assume_model_exists: true)
        instructions.each { |(text, boundary)| chat.with_instructions(text, append: true, cache_until_here: boundary) }
        chat
      end
    end

    def with_instructions(instructions : String?, *, append : Bool,
                          cache_until_here : Bool | Hash(String, JSON::Any), persist : Bool)
      if persist && instructions
        @instructions.clear unless append
        @instructions << {instructions, cache_until_here}
      end
      to_llm.with_instructions(instructions, append: append, cache_until_here: cache_until_here)
      self
    end

    def system_instructions_persisted?(instructions : Array({String, Bool | Hash(String, JSON::Any)})) : Bool
      @instructions == instructions
    end
  end

  class ChatA < FakeModel
    include MemoryRecord
    include CrystalLLM::Agent::ChatRecord

    class_getter saved = {} of Int64 => ChatA

    def self.create(*, model : String?, provider : String?, protocol : String?, assume_model_exists : Bool) : self
      record = new(model, provider, protocol, saved.size.to_i64 + 1)
      record.assume_model_exists = assume_model_exists
      saved[record.id.not_nil!] = record
    end

    def self.create!(**options) : self
      create(**options)
    end

    def self.find(id : String | Int64) : self
      saved[id.is_a?(String) ? id.to_i64 : id]
    end
  end

  # Answers `with_context`, as a record that builds its chat in a context.
  class ChatB < FakeModel
    include MemoryRecord
    include CrystalLLM::Agent::ChatRecord

    class_getter saved = {} of Int64 => ChatB
    getter context : CrystalLLM::Context?

    def self.create(*, model : String?, provider : String?, protocol : String?, assume_model_exists : Bool) : self
      record = new(model, provider, protocol, saved.size.to_i64 + 1)
      saved[record.id.not_nil!] = record
    end

    def self.create!(**options) : self
      create(**options)
    end

    def self.find(id : String | Int64) : self
      saved[id.is_a?(String) ? id.to_i64 : id]
    end

    def with_context(context : CrystalLLM::Context) : self
      @context = context
      self
    end
  end

  class AgentA < CrystalLLM::Agent
    chat_class ChatA
    model "scripted-1", provider: :scripted
    instructions "You are A."
  end

  class AgentB < CrystalLLM::Agent
    chat_class "AgentRecordHandleSpec::ChatB"
    model "scripted-2", provider: :scripted
    instructions "You are B."
    context { |config| config.request_timeout = 7 }
  end
end

describe CrystalLLM::Agent::RecordHandle do
  before_each do
    ChatSpec.script
    AgentRecordHandleSpec::ChatA.saved.clear
    AgentRecordHandleSpec::ChatB.saved.clear
  end

  it "creates and finds records of two chat classes in one program" do
    a = AgentRecordHandleSpec::AgentA.create
    b = AgentRecordHandleSpec::AgentB.create!
    a.should be_a(AgentRecordHandleSpec::ChatA)
    b.should be_a(AgentRecordHandleSpec::ChatB)
    a.as(AgentRecordHandleSpec::ChatA).instructions.should eq([{"You are A.", false}])
    b.as(AgentRecordHandleSpec::ChatB).instructions.should eq([{"You are B.", false}])

    found = AgentRecordHandleSpec::AgentA.find(a.as(AgentRecordHandleSpec::ChatA).id.not_nil!)
    found.should be(a)
    found.to_llm.model.id.should eq("scripted-1")
    found.to_llm.messages.map(&.content.to_s).should eq(["You are A."])
  end

  it "wraps a record given to new and gives it the agent's context" do
    record = AgentRecordHandleSpec::ChatB.create(model: "scripted-2", provider: "scripted", protocol: nil,
      assume_model_exists: false)
    agent = AgentRecordHandleSpec::AgentB.new(chat: record)

    agent.record.should be(record)
    agent.record_handle.not_nil!.record.should be(record)
    agent.chat.should be(record.to_llm)
    record.context.not_nil!.config.request_timeout.should eq(7)
    record.instructions.should eq([{"You are B.", false}])
  end

  it "wraps a record typed as the contract, as create returns it" do
    record = AgentRecordHandleSpec::AgentA.create
    agent = AgentRecordHandleSpec::AgentA.new(chat: record)

    agent.record.should be(record)
    agent.chat.should be(record.to_llm)
  end

  it "refuses to sync instructions on a record of another chat class" do
    record = AgentRecordHandleSpec::AgentB.create
    expect_raises(ArgumentError, "AgentRecordHandleSpec::ChatB is not a AgentRecordHandleSpec::ChatA") do
      AgentRecordHandleSpec::AgentA.sync_instructions(record)
    end
  end

  it "reaches the record through procs built for its class" do
    record = AgentRecordHandleSpec::ChatA.new("scripted-1", "scripted")
    handle = CrystalLLM::Agent::RecordHandle.for(record)

    handle.persisted?.should be_false
    handle.model_id.should eq("scripted-1")
    handle.provider.should eq("scripted")
    handle.protocol = "responses"
    handle.protocol.should eq("responses")
    handle.assume_model_exists = true
    record.assume_model_exists.should be_true
    handle.takes_context?.should be_false
    handle.with_instructions("Hi", append: false, cache_until_here: false, persist: true)
    handle.system_instructions_persisted?([{"Hi", false.as(Bool | Hash(String, JSON::Any))}]).should be_true
    handle.to_llm.should be(record.to_llm)
    handle.record.should be(record)
    CrystalLLM::Agent::RecordHandle.for(AgentRecordHandleSpec::ChatB.new(nil, nil)).takes_context?.should be_true
  end
end
