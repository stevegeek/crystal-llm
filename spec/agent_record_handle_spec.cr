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

  # Answers the chat operations, persisting what it runs, as a
  # persistence library's record does.
  class ChatC < FakeModel
    include MemoryRecord
    include CrystalLLM::Agent::ChatRecord

    # The operations called, with "+stream" for a streaming form.
    getter calls = [] of String
    # The messages saved, as `{role, content}`.
    getter saved_messages = [] of {String, String?}
    # The attachments `ask`, `say`, and `ask_later` were given.
    getter attachments = [] of CrystalLLM::QueuedMessage::Attachments
    # Whether `generate` and `compact` return nil, as a record does while
    # another process runs the chat.
    property busy = false
    # Raised by `generate` when set.
    property failure : Exception? = nil

    def self.create(*, model : String?, provider : String?, protocol : String?, assume_model_exists : Bool) : self
      new(model, provider, protocol, 1_i64)
    end

    def self.create!(**options) : self
      create(**options)
    end

    def self.find(id : String | Int64) : self
      raise "not found"
    end

    def ask(message : String | CrystalLLM::MCP::Prompt | Nil = nil, *, with attachments = nil) : CrystalLLM::Message
      persisted_ask("ask", message, attachments) { to_llm.ask(message.as(String?)) }
    end

    def ask(message : String | CrystalLLM::MCP::Prompt | Nil = nil, *, with attachments = nil,
            &block : CrystalLLM::Chunk ->) : CrystalLLM::Message
      persisted_ask("ask+stream", message, attachments) { to_llm.ask(message.as(String?), &block) }
    end

    def say(message : String | CrystalLLM::MCP::Prompt | Nil = nil, *, with attachments = nil) : CrystalLLM::Message
      persisted_ask("say", message, attachments) { to_llm.say(message.as(String?)) }
    end

    def say(message : String | CrystalLLM::MCP::Prompt | Nil = nil, *, with attachments = nil,
            &block : CrystalLLM::Chunk ->) : CrystalLLM::Message
      persisted_ask("say+stream", message, attachments) { to_llm.say(message.as(String?), &block) }
    end

    def ask_later(message : String | CrystalLLM::MCP::Prompt | Nil = nil, *, with attachments = nil) : self
      calls << "ask_later"
      @attachments << attachments
      save("user", message.as(String?))
      to_llm.ask_later(message.as(String?))
      self
    end

    def complete : CrystalLLM::Message?
      calls << "complete"
      saved(to_llm.complete)
    end

    def complete(&block : CrystalLLM::Chunk ->) : CrystalLLM::Message?
      calls << "complete+stream"
      saved(to_llm.complete(&block))
    end

    def generate : CrystalLLM::Message?
      calls << "generate"
      failure.try { |error| raise error }
      busy ? nil : saved(to_llm.generate)
    end

    def generate(&block : CrystalLLM::Chunk ->) : CrystalLLM::Message?
      calls << "generate+stream"
      busy ? nil : saved(to_llm.generate(&block))
    end

    def run_tools : self
      calls << "run_tools"
      to_llm.run_tools
      self
    end

    def step : CrystalLLM::Message?
      calls << "step"
      saved(to_llm.step)
    end

    def step(&block : CrystalLLM::Chunk ->) : CrystalLLM::Message?
      calls << "step+stream"
      saved(to_llm.step(&block))
    end

    def compact : CrystalLLM::Message?
      calls << "compact"
      busy ? nil : saved(CrystalLLM::Message.new(role: :assistant, content: "Compacted"))
    end

    def count_tokens(message : String? = nil) : Int64
      calls << "count_tokens"
      42_i64
    end

    private def persisted_ask(call : String, message, attachments, & : -> CrystalLLM::Message) : CrystalLLM::Message
      calls << call
      @attachments << attachments
      save("user", message.as(String?))
      saved(yield).not_nil!
    end

    private def saved(message : CrystalLLM::Message?) : CrystalLLM::Message?
      message.try { |reply| save(reply.role.to_s, reply.content.to_s) }
      message
    end

    private def save(role : String, content : String?) : Nil
      @saved_messages << {role, content}
    end
  end

  # Answers `ask` without `with:` and `complete` without a block only, so
  # the agent's `ask` and streamed `complete` run on its chat.
  class ChatD < FakeModel
    include MemoryRecord
    include CrystalLLM::Agent::ChatRecord

    getter calls = [] of String

    def self.create(*, model : String?, provider : String?, protocol : String?, assume_model_exists : Bool) : self
      new(model, provider, protocol, 1_i64)
    end

    def self.create!(**options) : self
      create(**options)
    end

    def self.find(id : String | Int64) : self
      raise "not found"
    end

    def ask(message : String) : CrystalLLM::Message?
      calls << "ask"
      to_llm.ask(message)
    end

    def complete : CrystalLLM::Message?
      calls << "complete"
      to_llm.complete
    end
  end

  # Answers the questions of its calls, as a persistence library's record
  # does, which reads and writes them in its rows.
  class ChatG < FakeModel
    include MemoryRecord
    include CrystalLLM::Agent::ChatRecord

    getter calls = [] of String
    getter question = CrystalLLM::Question.new("answer", {"message" => JSON::Any.new("Aisle?")}, id: "q1")

    def waiting? : Bool
      calls << "waiting?"
      true
    end

    def pending_questions : Array(CrystalLLM::Question)
      [question]
    end

    def answer(question : CrystalLLM::Question | String, value : JSON::Any?, values : Hash(String, JSON::Any)) : self
      calls << "answer #{question.is_a?(String) ? question : question.id} #{value.to_json} #{values.to_json}"
      self
    end

    def decline(question : CrystalLLM::Question | CrystalLLM::ToolCall | String, note = nil) : self
      calls << "decline #{question} #{note}"
      self
    end

    def approve(question : CrystalLLM::Question | CrystalLLM::ToolCall | String, *, remember : Bool = false,
                arguments = nil) : self
      calls << "approve #{question} #{remember} #{arguments.to_json}"
      self
    end
  end

  # The store a record keeps its files in, as a persistence library's is.
  class RecordStore < CrystalLLM::FileStore::Memory
    getter chat : FakeModel

    def initialize(@chat : FakeModel)
      super()
    end
  end

  # Keeps its files itself: `with_file_store` without a store gives its
  # chat a RecordStore, as ruby_llm's persisted chat gives its Active
  # Storage store.
  class ChatE < FakeModel
    include MemoryRecord
    include CrystalLLM::Agent::ChatRecord

    def self.create(*, model : String?, provider : String?, protocol : String?, assume_model_exists : Bool) : self
      new(model, provider, protocol, 1_i64)
    end

    def self.create!(**options) : self
      create(**options)
    end

    def self.find(id : String | Int64) : self
      raise "not found"
    end

    def with_file_store(*, inline_limit : Int | Bool = CrystalLLM::Chat::FileReferences::INLINE_LIMIT,
                        tools = CrystalLLM::FileStore::Tools::DEFAULT) : self
      to_llm.with_file_store(RecordStore.new(self), inline_limit: inline_limit, tools: tools)
      self
    end

    def with_file_store(store : CrystalLLM::Chat::FileReferences::StoreArgument?, *,
                        inline_limit : Int | Bool = CrystalLLM::Chat::FileReferences::INLINE_LIMIT,
                        tools = CrystalLLM::FileStore::Tools::DEFAULT) : self
      to_llm.with_file_store(store, inline_limit: inline_limit, tools: tools)
      self
    end
  end

  # Answers `with_file_store` only with a store, so it has none of its own.
  class ChatF < FakeModel
    include MemoryRecord
    include CrystalLLM::Agent::ChatRecord

    getter stores = [] of CrystalLLM::Chat::FileReferences::StoreArgument?

    def with_file_store(store : CrystalLLM::Chat::FileReferences::StoreArgument?, *,
                        inline_limit : Int | Bool = CrystalLLM::Chat::FileReferences::INLINE_LIMIT,
                        tools = CrystalLLM::FileStore::Tools::DEFAULT) : self
      @stores << store
      to_llm.with_file_store(store, inline_limit: inline_limit, tools: tools)
      self
    end
  end

  class StoringAgent < CrystalLLM::Agent
    chat_class ChatE
    model "scripted-1", provider: :scripted
    file_store inline_limit: 20_000, tools: :read
  end

  class MemoryStoringAgent < CrystalLLM::Agent
    chat_class ChatE
    model "scripted-1", provider: :scripted
    file_store :memory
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

  class AgentC < CrystalLLM::Agent
    chat_class ChatC
    model "scripted-1", provider: :scripted
    rescue_from CrystalLLM::RateLimitError, with: :busy

    private def busy
      CrystalLLM::Message.new(role: :assistant, content: "Try again later")
    end
  end

  def self.reply(content : String) : CrystalLLM::Message
    CrystalLLM::Message.new(role: :assistant, content: content, model: "scripted-1")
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

describe "CrystalLLM::Agent bound to a record" do
  before_each { ChatSpec.script }

  it "sends ask to the record, which persists the turn" do
    ChatSpec.script(AgentRecordHandleSpec.reply("Paris"))
    record = AgentRecordHandleSpec::AgentC.create.as(AgentRecordHandleSpec::ChatC)

    reply = AgentRecordHandleSpec::AgentC.new(chat: record).ask("Capital of France?", with: ["map.png"])

    reply.content.should eq("Paris")
    record.calls.should eq(["ask"])
    record.saved_messages.should eq([{"user", "Capital of France?"}, {"assistant", "Paris"}])
    record.attachments.should eq([["map.png"]])
    record.to_llm.messages.map(&.content.to_s).should eq(["Capital of France?", "Paris"])
  end

  it "sends every operation, streaming forms included, to the record" do
    ChatSpec.script(
      AgentRecordHandleSpec.reply("One"),
      ChatSpec.streamed("Tw", "o"),
      AgentRecordHandleSpec.reply("Three"),
      ChatSpec.streamed("Fo", "ur"),
      AgentRecordHandleSpec.reply("Five"),
      ChatSpec.streamed("Si", "x"),
      AgentRecordHandleSpec.reply("Seven"),
      ChatSpec.streamed("Ei", "ght"),
      AgentRecordHandleSpec.reply("Nine"),
      ChatSpec.streamed("Te", "n"),
    )
    record = AgentRecordHandleSpec::AgentC.create.as(AgentRecordHandleSpec::ChatC)
    agent = AgentRecordHandleSpec::AgentC.new(chat: record)
    chunks = [] of String?
    stream = ->(chunk : CrystalLLM::Chunk) { chunks << chunk.content; nil }

    agent.ask("1").content.should eq("One")
    agent.ask("2") { |chunk| stream.call(chunk) }.content.should eq("Two")
    agent.say("3").content.should eq("Three")
    agent.say("4") { |chunk| stream.call(chunk) }.content.should eq("Four")
    agent.ask_later("5").should be(record.to_llm)
    agent.complete.try(&.content).should eq("Five")
    agent.ask_later("6")
    agent.complete { |chunk| stream.call(chunk) }.try(&.content).should eq("Six")
    agent.ask_later("7")
    agent.generate.content.should eq("Seven")
    agent.ask_later("8")
    agent.generate { |chunk| stream.call(chunk) }.content.should eq("Eight")
    agent.run_tools.should be(record.to_llm)
    agent.ask_later("9")
    agent.step.try(&.content).should eq("Nine")
    agent.ask_later("10")
    agent.step { |chunk| stream.call(chunk) }.try(&.content).should eq("Ten")
    agent.compact.not_nil!.content.should eq("Compacted")
    agent.count_tokens("11").should eq(42)

    record.calls.should eq(%w[ask ask+stream say say+stream ask_later complete ask_later complete+stream
      ask_later generate ask_later generate+stream run_tools ask_later step ask_later step+stream compact
      count_tokens])
    chunks.should eq(%w[Tw o Fo ur Si x Ei ght Te n])
    record.saved_messages.map(&.[1]).should eq(%w[1 One 2 Two 3 Three 4 Four 5 Five 6 Six 7 Seven 8 Eight
      9 Nine 10 Ten Compacted])
  end

  it "runs the record's operations through the agent's rescue_from handlers" do
    record = AgentRecordHandleSpec::AgentC.create.as(AgentRecordHandleSpec::ChatC)
    record.failure = CrystalLLM::RateLimitError.new("slow down")

    AgentRecordHandleSpec::AgentC.new(chat: record).generate.content.should eq("Try again later")
    record.calls.should eq(["generate"])
  end

  it "raises when the record's generate returns no Message, and returns nil when it had nothing to compact" do
    record = AgentRecordHandleSpec::AgentC.create.as(AgentRecordHandleSpec::ChatC)
    record.busy = true
    agent = AgentRecordHandleSpec::AgentC.new(chat: record)

    expect_raises(CrystalLLM::Error, "AgentRecordHandleSpec::ChatC#generate returned no Message") { agent.generate }
    agent.compact.should be_nil
  end

  it "asks a record that keeps its questions for them, and gives it the decisions" do
    record = AgentRecordHandleSpec::ChatG.new("scripted-1", "scripted", nil, 1_i64)
    agent = CrystalLLM::Agent.new(chat: record)

    agent.waiting?.should be_true
    agent.pending_questions.should eq([record.question])
    agent.answer(record.question, "yes").should be(record.to_llm)
    agent.answer("q1", latitude: 1).should be(record.to_llm)
    agent.decline("q1", "No").should be(record.to_llm)
    agent.approve("call-1", remember: true, arguments: {"amount" => 20}).should be(record.to_llm)

    record.calls.should eq(["waiting?", %(answer q1 "yes" {}), %(answer q1 null {"latitude":1}), "decline q1 No",
                            %(approve call-1 true {"amount":20})])
  end

  it "asks the chat of any other record" do
    record = AgentRecordHandleSpec::ChatD.new("scripted-1", "scripted", nil, 1_i64)
    agent = CrystalLLM::Agent.new(chat: record)

    agent.waiting?.should be_false
    agent.pending_questions.should be_empty
    expect_raises(ArgumentError) { agent.answer("q1", "yes") }
    expect_raises(ArgumentError) { agent.decline("q1") }
  end

  it "refuses a caller's context for a class whose create takes none" do
    expect_raises(ArgumentError, "AgentRecordHandleSpec::ChatA.create! takes no context:") do
      AgentRecordHandleSpec::AgentA.create!(context: CrystalLLM.context)
    end
  end

  it "runs the forms a record does not define on its to_llm chat" do
    ChatSpec.script(AgentRecordHandleSpec.reply("One"), AgentRecordHandleSpec.reply("Two"),
      ChatSpec.streamed("Thr", "ee"))
    record = AgentRecordHandleSpec::ChatD.new("scripted-1", "scripted", nil, 1_i64)
    agent = CrystalLLM::Agent.new(chat: record)
    chunks = [] of String?

    agent.ask("1").content.should eq("One")
    agent.ask_later("2")
    agent.complete.try(&.content).should eq("Two")
    agent.ask_later("3")
    agent.complete { |chunk| chunks << chunk.content }.try(&.content).should eq("Three")

    record.calls.should eq(["complete"])
    chunks.should eq(%w[Thr ee])
  end

  it "runs the operations a record does not answer on its to_llm chat" do
    ChatSpec.script(AgentRecordHandleSpec.reply("Hi"))
    record = AgentRecordHandleSpec::AgentA.create.as(AgentRecordHandleSpec::ChatA)

    AgentRecordHandleSpec::AgentA.new(chat: record).ask("Hello").content.should eq("Hi")
    record.to_llm.messages.map(&.content.to_s).should eq(["You are A.", "Hello", "Hi"])
  end

  it "gives the chat the record's own store for a file_store declaration without a store" do
    record = AgentRecordHandleSpec::StoringAgent.create!.as(AgentRecordHandleSpec::ChatE)

    store = record.to_llm.file_store.should be_a(AgentRecordHandleSpec::RecordStore)
    store.chat.should be(record)
    record.to_llm.tools.keys.should eq(%w[list_files read_file search_files])
  end

  it "gives a record bound with new its own store too, and a declared store over it" do
    record = AgentRecordHandleSpec::ChatE.new("scripted-1", "scripted", nil, 1_i64)
    AgentRecordHandleSpec::StoringAgent.new(chat: record)
    record.to_llm.file_store.should be_a(AgentRecordHandleSpec::RecordStore)

    other = AgentRecordHandleSpec::ChatE.new("scripted-1", "scripted", nil, 2_i64)
    AgentRecordHandleSpec::MemoryStoringAgent.new(chat: other)
    other.to_llm.file_store.should be_a(CrystalLLM::FileStore::Memory)
    other.to_llm.file_store.should_not be_a(AgentRecordHandleSpec::RecordStore)
  end

  it "gives a record without a store of its own a new store in memory" do
    record = AgentRecordHandleSpec::ChatF.new("scripted-1", "scripted", nil, 1_i64)
    AgentRecordHandleSpec::StoringAgent.new(chat: record)

    record.stores.should be_empty
    record.to_llm.file_store.should be_a(CrystalLLM::FileStore::Memory)
    record.to_llm.file_store.should_not be_a(AgentRecordHandleSpec::RecordStore)
  end
end
