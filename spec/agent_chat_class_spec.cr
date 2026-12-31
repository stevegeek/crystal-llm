# ported from spec/ruby_llm/agent_rails_spec.rb @ ruby_llm 2.3.0 (the parts the core agent code does), against an in-memory ChatRecord.
# `MemoryChat` keeps what an `acts_as_chat` record keeps of the agent's
# work: its model and provider, its system message rows (replaced, appended,
# or left alone as ruby_llm's record does), the instructions applied
# without persisting them, and the protocol, `assume_model_exists`, and
# context it is given but does not save, and it calls the block
# `defer_context` gave it once it is valid, before it resolves its model. `chat` inside the agent is the
# record's `to_llm` and `record` the record, so blocks that read the
# record's id or class in ruby_llm read `record` here, and prompt
# templates, which see the Chat, print its model id where ruby_llm's print
# the record id. ruby_llm reads the record's protocol with
# `instance_variable_get(:@protocol)`; here it is `to_llm.@protocol`. A
# record's `rescue_from` handler gives a Message (an Array in ruby_llm does
# not stand in for one), and records what ruby_llm returns. The models are
# offline fakes on the scripted, fake, OpenAI, Anthropic, and OpenRouter
# providers; a model missing from the registry is removed from it, where
# ruby_llm stubs `Models.find`.
#
# Of 2.3.0's examples of the context `create` gives a record before it is
# saved, the ones here check the agent's side; the rest need a persistence
# library's callbacks and are ported in crystal-llm-marten.
#
# Not ported: what ActiveRecord itself does (saving the messages a chat
# adds, so the `messages_association` check of "applies callback macros to
# a found record"; Active Storage; `reload`). "sets the owner of a found
# record after its context and protocol, before its instructions" checks
# the context and protocol of the found record's chat instead of spying on
# the record as it builds it (`and_wrap_original`). "does not match a found
# record when the declared deployment has no target" stubs `Models.find` to
# raise ConfigurationError, which Crystal cannot. "does not apply options
# declared for the replaced model when creating" checks
# `assume_model_exists` is false: the record contract passes a Bool where
# ruby_llm passes nothing. The "Rails mode" examples of agent_dsl_spec.rb
# are in spec/agent_dsl_spec.cr.

require "./spec_helper"
require "./support/chat_helpers"

CrystalLLM::Prompt.add_root "spec/fixtures/prompts/app"

module AgentChatClassSpec
  # A saved message row.
  record Row, id : Int64, role : String, content : String?, cache_until_here : Bool

  # What the store keeps of a saved chat.
  class Saved
    property model_id : String?
    property provider : String?
    getter rows = [] of Row

    def initialize(@model_id : String? = nil, @provider : String? = nil)
    end
  end

  # A chat record kept in memory, standing in for an `acts_as_chat` model.
  class MemoryChat
    include CrystalLLM::Agent::ChatRecord
    include CrystalLLM::Accounting::Usage::Owner

    class_getter saved = {} of Int64 => Saved
    @@next_id = 0_i64
    @@next_row = 0_i64

    getter id : Int64?
    getter errors = [] of String
    getter assume_model_exists : Bool?
    getter protocol : String?
    getter context : CrystalLLM::Context?
    @saved : Saved
    @chat : CrystalLLM::Chat?
    @stale = false
    @deferred_context : Proc(Nil)? = nil
    @unpersisted = [] of {String, Bool, Bool | Hash(String, JSON::Any)}

    def initialize(*, model_id : String? = nil, provider : String? = nil, @protocol : String? = nil,
                   @assume_model_exists : Bool? = nil, @id : Int64? = nil, saved : Saved? = nil)
      @saved = saved || Saved.new(model_id, provider)
    end

    # The records `create!` refused, since the error does not carry them.
    class_getter invalid = [] of MemoryChat

    def self.create(*, model : String?, provider : String?, protocol : String?, assume_model_exists : Bool,
                    context : CrystalLLM::Context? = nil, & : self ->) : self
      record = new(protocol: protocol, assume_model_exists: assume_model_exists)
      record.with_context(context) if context
      yield record
      record.save(model, provider)
      record
    end

    def self.create!(*, model : String?, provider : String?, protocol : String?, assume_model_exists : Bool,
                     context : CrystalLLM::Context? = nil, & : self ->) : self
      record = create(model: model, provider: provider, protocol: protocol, assume_model_exists: assume_model_exists,
        context: context) { |chat| yield chat }
      invalid << record unless record.persisted?
      raise ArgumentError.new("Validation failed: #{record.errors.join(", ")}") unless record.persisted?

      record
    end

    def self.create(**options) : self
      create(**options) { }
    end

    def self.create!(**options) : self
      create!(**options) { }
    end

    def self.find(id : String | Int64) : self
      key = id.is_a?(String) ? id.to_i64 : id
      new(id: key, saved: @@saved[key]? || raise KeyError.new("Couldn't find #{name} with id=#{id}"))
    end

    # Resolves the model as the record does, and saves the record when it
    # is valid.
    def save(model : String?, provider : String?) : Nil
      validate
      return unless errors.empty?

      if deferred = @deferred_context
        @deferred_context = nil
        deferred.call
      end
      resolve(model, provider)
      @id = @@next_id += 1
      @@saved[@id.not_nil!] = @saved
    end

    def validate : Nil
    end

    def persisted? : Bool
      !@id.nil?
    end

    def model_id : String?
      @saved.model_id
    end

    def provider : String?
      @saved.provider
    end

    def assume_model_exists=(value : Bool)
      @assume_model_exists = value
    end

    def protocol=(protocol : String?)
      @protocol = protocol
      @stale = true if @chat
    end

    # Sets the context the record builds its chat with, and moves a chat
    # it built already to it. Not saved.
    def with_context(context : CrystalLLM::Context?) : self
      @context = context
      @chat.try(&.with_context(context))
      self
    end

    def defer_context(&block : ->) : self
      @deferred_context = block
      self
    end

    def discard_deferred_context : self
      @deferred_context = nil
      self
    end

    def to_llm : CrystalLLM::Chat
      chat = @chat ||= build_llm_chat
      if @stale
        chat.with_model(model_id, provider: provider, protocol: protocol, assume_model_exists: assume_model_exists || false)
        @stale = false
      end
      chat
    end

    def with_model(model : String?, *, provider : String? = nil, protocol : String? = nil,
                   assume_model_exists : Bool = false) : self
      @protocol = protocol
      @assume_model_exists = assume_model_exists
      resolve(model, provider)
      @stale = true if @chat
      self
    end

    def with_instructions(instructions : String?, *, append : Bool = false,
                          cache_until_here : Bool | Hash(String, JSON::Any) = false, persist : Bool = true)
      to_llm
      if persist
        if instructions.nil?
          rows.reject!(&.role.== "system")
        elsif append
          add_row("system", instructions, cache_until_here)
        else
          replace_system_rows(instructions, cache_until_here)
        end
      elsif instructions.nil?
        @unpersisted.clear
      elsif append
        @unpersisted << {instructions, append, cache_until_here}
      else
        @unpersisted = [{instructions, append, cache_until_here}]
      end
      sync_messages(to_llm)
      self
    end

    def system_instructions_persisted?(instructions : Array({String, Bool | Hash(String, JSON::Any)})) : Bool
      system_rows.map { |row| {row.content, row.cache_until_here} } ==
        instructions.map { |(content, boundary)| {content.as(String?), boundary != false} }
    end

    def add_message(*, role : String | Symbol, content : String) : Nil
      add_row(role.to_s, content, false)
      sync_messages(to_llm)
    end

    def ask(message : String) : CrystalLLM::Message?
      to_llm.ask(message)
    end

    def complete : CrystalLLM::Message?
      to_llm.complete
    end

    def rows : Array(Row)
      @saved.rows
    end

    def system_rows : Array(Row)
      rows.select(&.role.== "system")
    end

    def system_contents : Array(String?)
      system_rows.map(&.content)
    end

    # Looks the model up in the registry with the record's context: an
    # unknown one is taken as given when the record assumes it exists.
    private def resolve(model : String?, provider : String?) : Nil
      config = context.try(&.config) || CrystalLLM.config
      model_id = model || config.default_model.not_nil!
      found = begin
        CrystalLLM.models.find_configured(model_id, provider: provider, config: config)
      rescue error : CrystalLLM::ModelNotFoundError
        raise error unless assume_model_exists && provider

        CrystalLLM::Model.default(model_id, provider)
      end
      @saved.model_id = found.id
      @saved.provider = found.provider
    end

    private def build_llm_chat : CrystalLLM::Chat
      chat = (context || CrystalLLM).chat(model: model_id, provider: provider, protocol: protocol,
        assume_model_exists: assume_model_exists || false)
      sync_messages(chat)
      chat
    end

    private def sync_messages(chat : CrystalLLM::Chat) : Nil
      chat.messages = rows.map do |row|
        message = CrystalLLM::Message.new(role: row.role, content: row.content)
        row.cache_until_here ? message.cache_until_here : message
      end
      @unpersisted.each do |(text, append, boundary)|
        chat.with_instructions(text, append: append, cache_until_here: boundary)
      end
    end

    private def add_row(role : String, content : String, boundary : Bool | Hash(String, JSON::Any)) : Nil
      rows << Row.new(@@next_row += 1, role, content, boundary != false)
    end

    # Updates a single system row in place when it changed, as ruby_llm's
    # record does, or replaces them all.
    private def replace_system_rows(instructions : String, boundary : Bool | Hash(String, JSON::Any)) : Nil
      existing = system_rows
      if existing.size == 1
        row = existing.first
        updated = Row.new(row.id, row.role, instructions, boundary != false)
        rows[rows.index!(row)] = updated unless updated == row
      else
        rows.reject!(&.role.== "system")
        add_row("system", instructions, boundary)
      end
    end
  end

  class RefusedChat < MemoryChat
    property? allowed = false

    def validate : Nil
      errors << "Refused" unless allowed?
    end
  end

  class FirstChat < MemoryChat
  end

  class SecondChat < MemoryChat
  end

  # Registers the providers and an offline registry: the fake and scripted
  # models, two OpenAI models, an Anthropic one, and an OpenRouter alias
  # target.
  def self.configure : Nil
    ChatSpec.script
    config = CrystalLLM.config
    CrystalLLM::Provider.register(:openai, CrystalLLM::Providers::OpenAI)
    CrystalLLM::Provider.register(:anthropic, CrystalLLM::Providers::Anthropic)
    CrystalLLM::Provider.register(:openrouter, CrystalLLM::Providers::OpenRouter)
    CrystalLLM::Provider.register(:vertexai, CrystalLLM::Providers::VertexAI)
    config.openai_api_key = "test-key"
    config.anthropic_api_key = "test-key"
    config.openrouter_api_key = "test-key"
    use_registry(with_alias_target: true)
  end

  def self.use_registry(*, with_alias_target : Bool) : Nil
    models = (ChatSpec::MODELS + ChatSpec::SCRIPTED_MODELS).map do |id|
      provider = id.starts_with?("scripted") ? "scripted" : "fake"
      on(id, provider)
    end
    models << on(OPENAI, "openai") << on(OPENAI_ALTERNATE, "openai") << on(ANTHROPIC, "anthropic")
    models << on("anthropic/claude-sonnet-5", "openrouter") if with_alias_target
    CrystalLLM.config.model_registry_store = ChatSpec::RegistryStore.new(models)
    CrystalLLM::Models.reset!
  end

  def self.on(id : String, provider : String) : CrystalLLM::Model
    CrystalLLM::Model.new(FakeLLM.model(id).to_h.merge({"provider" => JSON::Any.new(provider)}))
  end

  OPENAI           = "gpt-test-1"
  OPENAI_ALTERNATE = "gpt-test-2"
  ANTHROPIC        = "claude-test-1"

  def self.memory(record : CrystalLLM::Agent::ChatRecord) : MemoryChat
    record.as(MemoryChat)
  end

  def self.protocol(record : CrystalLLM::Agent::ChatRecord) : String?
    record.to_llm.@protocol
  end

  def self.answer(content : String = "Hello") : CrystalLLM::Message
    CrystalLLM::Message.new(role: :assistant, content: content, input_tokens: 1, output_tokens: 1)
  end

  class CredentialsAgent < CrystalLLM::Agent
    chat_class MemoryChat
    model OPENAI, provider: :openai
    context do |config|
      config.openai_api_key = "agent-key"
      config.openai_api_base = "https://example.com/v1"
    end
  end

  class OwnerAgent < CrystalLLM::Agent
    chat_class MemoryChat
    model OPENAI, provider: :openai, protocol: :responses
    owner { record.as(MemoryChat) }
    instructions { "Owner #{chat.owner.as(MemoryChat).id}" }
    context do |config|
      config.openai_api_key = "agent-key"
      config.openai_api_base = "https://example.com/v1"
    end
  end

  class CallbackAgent < CrystalLLM::Agent
    chat_class MemoryChat
    model "scripted-1"
    inputs :account
    after_message :note, if: -> { account == "acme" }
    class_getter events = [] of {String, String, String?}

    private def note(message)
      CallbackAgent.events << {account.as_s, chat.class.name, message.content}
    end
  end

  class RescuingAgent < CrystalLLM::Agent
    chat_class MemoryChat
    model "scripted-1"
    inputs :account
    class_getter handled = [] of {String, CrystalLLM::Agent::ChatRecord?, String, String}

    rescue_from CrystalLLM::RateLimitError do |error|
      RescuingAgent.handled << {self.class.name, record, account.as_s, error.class.name}
      CrystalLLM::Message.new(role: :assistant, content: "handled")
    end
  end

  class RefusedAgent < CrystalLLM::Agent
    chat_class RefusedChat
    model OPENAI
    instructions "Be brief"
  end

  # Picks the model of the chats it creates with its context.
  class DefaultModelAgent < CrystalLLM::Agent
    chat_class MemoryChat
    context do |config|
      config.default_model = ANTHROPIC
      config.anthropic_api_key = "agent-anthropic-key"
    end
  end

  # Declares neither a model nor a context.
  class BareAgent < CrystalLLM::Agent
    chat_class MemoryChat
  end

  # Notes each evaluation of its context: whether the record was saved.
  class DeferredContextAgent < CrystalLLM::Agent
    chat_class MemoryChat
    inputs api_key : String
    class_getter saved = [] of Bool
    context -> do
      DeferredContextAgent.saved << record.as(MemoryChat).persisted?
      CrystalLLM.context do |config|
        config.default_model = ANTHROPIC
        config.anthropic_api_key = api_key
      end
    end
  end

  class RefusedContextAgent < CrystalLLM::Agent
    chat_class RefusedChat
    class_property evaluations = 0
    context -> do
      RefusedContextAgent.evaluations += 1
      CrystalLLM.context
    end
  end

  # A context that names the model of the caller, or of nobody.
  def self.context_on(model : String) : CrystalLLM::Context
    CrystalLLM.context do |config|
      config.default_model = model
      config.openai_api_key = "caller-openai-key"
      config.anthropic_api_key = "caller-anthropic-key"
    end
  end

  # Renders the conventional prompt with its display_name, given as a
  # shorthand local.
  class DisplayNameAgent < CrystalLLM::Agent
    chat_class MemoryChat
    model "scripted-1"
    inputs display_name : String
    instructions display_name: -> { display_name }
  end

  class DefaultPromptAgent < CrystalLLM::Agent
    chat_class MemoryChat
    model "scripted-1"
    instructions
  end

  class ImplicitPromptAgent < CrystalLLM::Agent
    chat_class MemoryChat
    model "scripted-1"
  end

  class NoInstructionsAgent < CrystalLLM::Agent
    chat_class MemoryChat
    model "scripted-1"
  end

  class MissingPromptAgent < CrystalLLM::Agent
    chat_class MemoryChat
    model "scripted-1"
    instructions { prompt("instructions") }
  end

  class ChatContextAgent < CrystalLLM::Agent
    chat_class MemoryChat
    model "scripted-1"
    instructions { "chat-class: #{record.class.name}" }
  end

  class DynamicModelAgent < CrystalLLM::Agent
    chat_class MemoryChat
    inputs quality : String
    model { quality == "high" ? OPENAI_ALTERNATE : OPENAI }
  end

  class DynamicContextAgent < CrystalLLM::Agent
    chat_class MemoryChat
    model "scripted-1"
    inputs timeout : Int32
    class_getter seen = [] of CrystalLLM::Agent::ChatRecord?
    context -> do
      DynamicContextAgent.seen << record
      CrystalLLM.context { |config| config.request_timeout = timeout }
    end
  end

  class LayeredInstructionsAgent < CrystalLLM::Agent
    chat_class MemoryChat
    model "scripted-1"
    instructions "Stable policy", cache_until_here: true
    instructions append: true, persist: false do
      "Current chat #{record.as(MemoryChat).id}"
    end
  end

  class TwoInstructionsAgent < CrystalLLM::Agent
    chat_class MemoryChat
    model "scripted-1"
    instructions "You are a helpful assistant."
    instructions "Answer in French.", append: true
  end

  class LanguageAgent < CrystalLLM::Agent
    chat_class MemoryChat
    model "scripted-1"
    inputs language : String
    instructions "You are a helpful assistant."
    instructions(append: true) { "Answer in #{language}." }
    instructions(append: true) { "Be brief." if language == "French" }
  end

  class CachedLanguageAgent < LanguageAgent
    instructions "You are a helpful assistant.", cache_until_here: true
    instructions(append: true) { "Answer in #{language}." }
  end

  class PersistenceAgent < CrystalLLM::Agent
    chat_class MemoryChat
    model "scripted-1"
    inputs version : String
    instructions { "Stable #{version}" }
    instructions append: true, persist: false do
      "Runtime #{version}"
    end
  end

  class InheritedParentAgent < CrystalLLM::Agent
    chat_class MemoryChat
    model "scripted-1"
    instructions "Inherited policy", cache_until_here: true
    instructions(append: true, persist: false) { "Runtime chat #{record.as(MemoryChat).id}" }
  end

  class InheritedChildAgent < InheritedParentAgent
  end

  class PromptParentAgent < CrystalLLM::Agent
    chat_class MemoryChat
    model "scripted-1"
    instructions "Inherited policy", cache_until_here: true
  end

  # Has the conventional prompt `prompt_child_agent/instructions`.
  class PromptChildAgent < PromptParentAgent
  end

  class PlainAgent < CrystalLLM::Agent
    model "scripted-1"
  end

  class AssumeExistsAgent < CrystalLLM::Agent
    chat_class MemoryChat
    model "not-a-real-model", provider: :openai, assume_model_exists: true
    instructions "Hello"
  end

  class ProtocolAgent < CrystalLLM::Agent
    chat_class MemoryChat
    model OPENAI, protocol: :chat_completions
    instructions "Hello"
  end

  class ReplacedAgent < CrystalLLM::Agent
    chat_class MemoryChat
    model ANTHROPIC, provider: :anthropic
    instructions "Hello"
  end

  class DeclaredWithOptionsAgent < CrystalLLM::Agent
    chat_class MemoryChat
    model "unlisted-model", provider: :anthropic, protocol: :anthropic, assume_model_exists: true
  end

  class DeclaredProtocolAgent < CrystalLLM::Agent
    chat_class MemoryChat
    model OPENAI, provider: :openai, protocol: :responses
  end

  class BlockProtocolAgent < CrystalLLM::Agent
    chat_class MemoryChat
    model(protocol: :anthropic) { ANTHROPIC }
  end

  class DeclaredModelAgent < CrystalLLM::Agent
    chat_class MemoryChat
  end

  class AliasAgent < CrystalLLM::Agent
    chat_class MemoryChat
    model "claude-sonnet-5", provider: :openrouter, assume_model_exists: true
  end

  class AliasProtocolAgent < CrystalLLM::Agent
    chat_class MemoryChat
    model "claude-sonnet-5", provider: :openrouter, protocol: :chat_completions
  end

  class PendingAliasAgent < CrystalLLM::Agent
    chat_class MemoryChat
    model "claude-opus-4-1", provider: :vertexai, protocol: :anthropic
  end

  class ProviderOnlyAgent < CrystalLLM::Agent
    chat_class MemoryChat
    model provider: :openai, assume_model_exists: true
  end
end

describe CrystalLLM::Agent do
  before_each { AgentChatClassSpec.configure }

  it "uses block-configured credentials when creating and finding a chat" do
    CrystalLLM.config.openai_api_key = nil
    agent = AgentChatClassSpec::CredentialsAgent

    chat = agent.create!

    chat.to_llm.provider.config.openai_api_key.should eq("agent-key")
    agent.find(AgentChatClassSpec.memory(chat).id.not_nil!).to_llm.provider.config.openai_api_base
      .should eq("https://example.com/v1")
    CrystalLLM.config.openai_api_key.should be_nil
  end

  it "resolves the default model from the agent context when creating a chat" do
    CrystalLLM.config.default_model = AgentChatClassSpec::OPENAI
    agent = AgentChatClassSpec::DefaultModelAgent

    {agent.create!, agent.create}.each do |created|
      {created.model_id, created.provider}.should eq({AgentChatClassSpec::ANTHROPIC, "anthropic"})
    end
  end

  it "resolves the model with the agent context over a caller context, as Agent.chat does" do
    agent = AgentChatClassSpec::DefaultModelAgent
    caller_context = AgentChatClassSpec.context_on(AgentChatClassSpec::OPENAI)

    created = AgentChatClassSpec.memory(agent.create!(context: caller_context))
    plain = agent.chat(context: caller_context)

    created.model_id.should eq(plain.model.id)
    created.model_id.should eq(AgentChatClassSpec::ANTHROPIC)
    created.context.not_nil!.should be(plain.context)
  end

  it "keeps a caller context when the agent declares none" do
    CrystalLLM.config.default_model = AgentChatClassSpec::OPENAI
    agent = AgentChatClassSpec::BareAgent
    caller_context = AgentChatClassSpec.context_on(AgentChatClassSpec::ANTHROPIC)

    created = AgentChatClassSpec.memory(agent.create!(context: caller_context))

    created.context.not_nil!.should be(caller_context)
    created.model_id.should eq(AgentChatClassSpec::ANTHROPIC)
    created.to_llm.context.not_nil!.should be(caller_context)
    agent.chat(context: caller_context).context.not_nil!.should be(caller_context)
    agent.new(context: caller_context).context.not_nil!.should be(caller_context)
  end

  it "evaluates a deferred context once, before the created record is saved and its model resolved" do
    CrystalLLM.config.default_model = AgentChatClassSpec::OPENAI
    agent = AgentChatClassSpec::DeferredContextAgent
    agent.saved.clear

    created = AgentChatClassSpec.memory(agent.create!(api_key: "tenant-anthropic-key"))

    agent.saved.should eq([false])
    created.model_id.should eq(AgentChatClassSpec::ANTHROPIC)
    created.context.not_nil!.config.anthropic_api_key.should eq("tenant-anthropic-key")
  end

  it "does not evaluate a deferred context for a refused record, nor when it is saved later" do
    CrystalLLM.config.default_model = AgentChatClassSpec::OPENAI
    agent = AgentChatClassSpec::RefusedContextAgent
    agent.evaluations = 0

    refused = AgentChatClassSpec.memory(agent.create)
    expect_raises(ArgumentError, "Validation failed: Refused") { agent.create! }
    [refused, AgentChatClassSpec::RefusedChat.invalid.pop].each do |chat|
      chat.as(AgentChatClassSpec::RefusedChat).allowed = true
      chat.errors.clear
      chat.save(nil, nil)
      chat.persisted?.should be_true
      chat.context.should be_nil
    end
    agent.evaluations.should eq(0)
  end

  it "sets the owner of a found record after its context and protocol, before its instructions" do
    CrystalLLM.config.openai_api_key = nil
    agent = AgentChatClassSpec::OwnerAgent
    id = AgentChatClassSpec.memory(agent.create!).id.not_nil!

    record = agent.find(id)

    {record.to_llm.context.try(&.config.openai_api_base), AgentChatClassSpec.protocol(record)}
      .should eq({"https://example.com/v1", "responses"})
    record.to_llm.owner.should be(record)
    agent.new(chat: record).owner.should be(record)
    record.to_llm.messages.first.content.should eq("Owner #{id}")
  end

  it "applies callback macros to a found record, running them on an agent with its inputs" do
    ChatSpec.script(AgentChatClassSpec.answer)
    agent = AgentChatClassSpec::CallbackAgent
    record = AgentChatClassSpec.memory(agent.find(AgentChatClassSpec.memory(agent.create!).id.not_nil!, account: "acme"))

    record.ask("Hi")

    agent.events.should eq([{"acme", "CrystalLLM::Chat", "Hello"}])
  end

  describe "rescue_from on records" do
    before_each { AgentChatClassSpec::RescuingAgent.handled.clear }

    it "runs handlers on a record from ::find, the way a generated job calls it" do
      agent = AgentChatClassSpec::RescuingAgent
      record = AgentChatClassSpec.memory(agent.find(AgentChatClassSpec.memory(agent.create!).id.not_nil!, account: "acme"))
      ChatSpec.script(CrystalLLM::RateLimitError.new("slow down"))
      record.add_message(role: :user, content: "hi")

      record.complete.try(&.content).should eq("handled")
      agent.handled.should eq([{agent.name, record, "acme", "CrystalLLM::RateLimitError"}])
    end

    it "runs handlers on a record from ::create" do
      agent = AgentChatClassSpec::RescuingAgent
      record = AgentChatClassSpec.memory(agent.create(account: "acme"))
      ChatSpec.script(CrystalLLM::RateLimitError.new("slow down"))

      record.ask("hi").try(&.content).should eq("handled")
      agent.handled.should eq([{agent.name, record, "acme", "CrystalLLM::RateLimitError"}])
    end

    it "runs handlers on a record from ::create!" do
      agent = AgentChatClassSpec::RescuingAgent
      record = AgentChatClassSpec.memory(agent.create!(account: "acme"))
      ChatSpec.script(CrystalLLM::RateLimitError.new("slow down"))

      record.ask("hi").try(&.content).should eq("handled")
      agent.handled.should eq([{agent.name, record, "acme", "CrystalLLM::RateLimitError"}])
    end

    it "leaves a record found through the model alone" do
      agent = AgentChatClassSpec::RescuingAgent
      record = AgentChatClassSpec::MemoryChat.find(AgentChatClassSpec.memory(agent.create!).id.not_nil!)
      ChatSpec.script(CrystalLLM::RateLimitError.new("slow down"))

      expect_raises(CrystalLLM::RateLimitError) { record.ask("hi") }
    end
  end

  it "returns an invalid record from .create with its errors" do
    chat = AgentChatClassSpec.memory(AgentChatClassSpec::RefusedAgent.create)

    chat.persisted?.should be_false
    chat.errors.should eq(["Refused"])
  end

  it "creates a Rails chat via .create! and renders prompt shorthand instructions" do
    chat = AgentChatClassSpec.memory(AgentChatClassSpec::DisplayNameAgent.create!(display_name: "Ava"))

    chat.should be_a(AgentChatClassSpec::MemoryChat)
    chat.system_rows.size.should eq(1)
    chat.system_rows.first.content.should eq("System for Ava on scripted-1")
  end

  it "loads instructions.txt.erb when instructions is called without arguments" do
    chat = AgentChatClassSpec.memory(AgentChatClassSpec::DefaultPromptAgent.create!)

    chat.system_rows.first.content.should eq("Default prompt for chat on scripted-1")
  end

  it "loads instructions.txt.erb automatically when a named agent has no instructions macro" do
    chat = AgentChatClassSpec.memory(AgentChatClassSpec::ImplicitPromptAgent.create!)

    chat.system_rows.first.content.should eq("Implicit prompt for chat on scripted-1")
  end

  it "does not add instructions when no instructions macro or conventional prompt exists" do
    chat = AgentChatClassSpec.memory(AgentChatClassSpec::NoInstructionsAgent.create!)

    chat.system_rows.should be_empty
  end

  it "raises when an explicitly referenced prompt file is missing" do
    expect_raises(CrystalLLM::PromptNotFoundError, /Prompt file not found/) do
      AgentChatClassSpec::MissingPromptAgent.create!
    end
  end

  it "exposes chat_class record as chat in execution context for .create! and .find" do
    agent = AgentChatClassSpec::ChatContextAgent

    created = AgentChatClassSpec.memory(agent.create!)
    created.system_rows.first.content.should eq("chat-class: AgentChatClassSpec::MemoryChat")

    loaded = agent.find(created.id.not_nil!)
    loaded.to_llm.messages.first.content.should eq("chat-class: AgentChatClassSpec::MemoryChat")
  end

  it "picks the model with a block when creating a Rails chat" do
    agent = AgentChatClassSpec::DynamicModelAgent

    agent.create!(quality: "high").model_id.should eq(AgentChatClassSpec::OPENAI_ALTERNATE)
    agent.create!(quality: "low").model_id.should eq(AgentChatClassSpec::OPENAI)
  end

  it "resolves a deferred context from inputs for Rails chats" do
    agent = AgentChatClassSpec::DynamicContextAgent
    agent.seen.clear

    created = agent.create!(timeout: 42)
    loaded = agent.find(AgentChatClassSpec.memory(created).id.not_nil!, timeout: 84)

    agent.seen.first.should be(created)
    agent.seen.last.should be(loaded)
    created.to_llm.context.try(&.config.request_timeout).should eq(42)
    created.to_llm.provider.config.request_timeout.should eq(42)
    loaded.to_llm.context.try(&.config.request_timeout).should eq(84)
    loaded.to_llm.provider.config.request_timeout.should eq(84)
  end

  it "finds a Rails chat and applies runtime instructions without persisting them" do
    agent = AgentChatClassSpec::DisplayNameAgent
    chat = AgentChatClassSpec.memory(agent.create!(display_name: "Ava"))
    persisted_system = chat.system_rows.first.content

    loaded = AgentChatClassSpec.memory(agent.find(chat.id.not_nil!, display_name: "Bea"))
    runtime_chat = loaded.to_llm

    loaded.system_rows.size.should eq(1)
    loaded.system_rows.first.content.should eq(persisted_system)
    runtime_chat.messages.first.content.should eq("System for Bea on scripted-1")
  end

  it "combines persisted and unpersisted instruction declarations" do
    agent = AgentChatClassSpec::LayeredInstructionsAgent

    created = AgentChatClassSpec.memory(agent.create!)

    created.system_rows.map { |row| {row.content, row.cache_until_here} }.should eq([{"Stable policy", true}])
    created.to_llm.messages.map(&.content).should eq(["Stable policy", "Current chat #{created.id}"])

    loaded = AgentChatClassSpec.memory(agent.find(created.id.not_nil!))
    loaded.system_rows.map { |row| {row.content, row.cache_until_here} }.should eq([{"Stable policy", true}])
    loaded.to_llm.messages.map(&.content).should eq(["Stable policy", "Current chat #{created.id}"])
    loaded.to_llm.messages.map(&.cache_until_here?).should eq([true, false])
  end

  it "leaves unchanged system rows in place when applied to an existing record" do
    agent = AgentChatClassSpec::TwoInstructionsAgent
    record = AgentChatClassSpec.memory(agent.create!)
    record.add_message(role: :user, content: "Hello")
    rows = record.rows.dup

    2.times { agent.new(chat: AgentChatClassSpec::MemoryChat.find(record.id.not_nil!)) }

    record.rows.should eq(rows)
    agent.new(chat: AgentChatClassSpec::MemoryChat.find(record.id.not_nil!)).messages.map(&.content)
      .should eq(["You are a helpful assistant.", "Answer in French.", "Hello"])
  end

  it "replaces system rows when the declared instructions change" do
    record = AgentChatClassSpec.memory(AgentChatClassSpec::LanguageAgent.create!(language: "French"))
    system_rows = -> { record.system_rows.map { |row| {row.content, row.cache_until_here} } }

    AgentChatClassSpec::LanguageAgent.new(chat: AgentChatClassSpec::MemoryChat.find(record.id.not_nil!), language: "Dutch")
    system_rows.call.should eq([{"You are a helpful assistant.", false}, {"Answer in Dutch.", false}])

    AgentChatClassSpec::CachedLanguageAgent.new(chat: AgentChatClassSpec::MemoryChat.find(record.id.not_nil!), language: "Dutch")
    system_rows.call.should eq([{"You are a helpful assistant.", true}, {"Answer in Dutch.", false}])
  end

  it "syncs only persistent instruction declarations" do
    agent = AgentChatClassSpec::PersistenceAgent

    chat = AgentChatClassSpec.memory(agent.create!(version: "one"))
    agent.sync_instructions(chat, version: "two")

    AgentChatClassSpec::MemoryChat.find(chat.id.not_nil!).system_contents.should eq(["Stable two"])
  end

  it "preserves inherited instruction persistence and caching on create and find" do
    child = AgentChatClassSpec::InheritedChildAgent

    created = AgentChatClassSpec.memory(child.create!)
    loaded = AgentChatClassSpec.memory(child.find(created.id.not_nil!))

    [created, loaded].each do |record|
      record.system_rows.map { |row| {row.content, row.cache_until_here} }.should eq([{"Inherited policy", true}])
      record.to_llm.messages.map(&.content).should eq(["Inherited policy", "Runtime chat #{created.id}"])
      record.to_llm.messages.map(&.cache_until_here?).should eq([true, false])
    end
  end

  it "prefers child declarations and prompts to inherited instructions on Rails records" do
    child = AgentChatClassSpec::PromptChildAgent

    record = AgentChatClassSpec.memory(child.create!)
    record.system_rows.map { |row| {row.content, row.cache_until_here} }.should eq([{"Child prompt", false}])

    child.instructions "Child inline instructions", append: true
    child.sync_instructions(record)

    AgentChatClassSpec::MemoryChat.find(record.id.not_nil!).system_contents
      .should eq(["Child prompt", "Child inline instructions"])
    AgentChatClassSpec.memory(child.create!).system_contents.should eq(["Child inline instructions"])
  end

  it "keeps runtime instructions on repeated to_llm calls after find" do
    agent = AgentChatClassSpec::DisplayNameAgent

    chat = AgentChatClassSpec.memory(agent.create!(display_name: "Ava"))
    loaded = agent.find(chat.id.not_nil!, display_name: "Bea")

    loaded.to_llm.messages.first.content.should eq("System for Bea on scripted-1")
    loaded.to_llm.messages.first.content.should eq("System for Bea on scripted-1")
  end

  it "syncs instructions explicitly via .sync_instructions" do
    agent = AgentChatClassSpec::DisplayNameAgent
    reload = ->(chat : AgentChatClassSpec::MemoryChat) { AgentChatClassSpec::MemoryChat.find(chat.id.not_nil!) }

    chat = AgentChatClassSpec.memory(agent.create!(display_name: "Ava"))
    chat.system_rows.first.content.should eq("System for Ava on scripted-1")

    agent.find(chat.id.not_nil!, display_name: "Bea")
    reload.call(chat).system_rows.first.content.should eq("System for Ava on scripted-1")

    agent.sync_instructions(chat, display_name: "Bea")
    reload.call(chat).system_rows.first.content.should eq("System for Bea on scripted-1")

    agent.sync_instructions(chat.id.not_nil!, display_name: "Cia")
    reload.call(chat).system_rows.first.content.should eq("System for Cia on scripted-1")
  end

  it "raises when .create! is used without chat_class" do
    expect_raises(ArgumentError, /chat_class must be configured/) do
      AgentChatClassSpec::PlainAgent.create!
    end
  end

  it "propagates assume_model_exists from class config when using find" do
    agent = AgentChatClassSpec::AssumeExistsAgent

    created = AgentChatClassSpec.memory(agent.create!)
    agent.find(created.id.not_nil!)
  end

  it "propagates assume_model_exists from class config when using sync_instructions with id" do
    agent = AgentChatClassSpec::AssumeExistsAgent

    created = AgentChatClassSpec.memory(agent.create!)
    agent.sync_instructions(created.id.not_nil!)
  end

  it "propagates assume_model_exists from class config when initializing with a reloaded chat record" do
    agent = AgentChatClassSpec::AssumeExistsAgent

    created = AgentChatClassSpec.memory(agent.create!)
    reloaded = AgentChatClassSpec::MemoryChat.find(created.id.not_nil!)
    agent.new(chat: reloaded)
  end

  it "forwards the protocol model option to created and found Rails chat records" do
    agent = AgentChatClassSpec::ProtocolAgent

    created = AgentChatClassSpec.memory(agent.create!)
    AgentChatClassSpec.protocol(created).should eq("chat_completions")

    found = agent.find(created.id.not_nil!)
    AgentChatClassSpec.protocol(found).should eq("chat_completions")
  end

  context "when the caller passes a model" do
    model_and_provider = ->(record : CrystalLLM::Agent::ChatRecord) do
      {record.model_id, record.provider, record.to_llm.model.id, record.to_llm.provider.slug}
    end
    openai = AgentChatClassSpec::OPENAI

    it "replaces the declared model and its provider on create!" do
      created = AgentChatClassSpec::ReplacedAgent.create!(model: openai)

      model_and_provider.call(created).should eq({openai, "openai", openai, "openai"})
    end

    it "replaces the declared model and its provider on create" do
      created = AgentChatClassSpec::ReplacedAgent.create(model: openai)

      created.persisted?.should be_true
      model_and_provider.call(created).should eq({openai, "openai", openai, "openai"})
    end

    it "keeps the replacement when the record is found again" do
      created = AgentChatClassSpec.memory(AgentChatClassSpec::ReplacedAgent.create!(model: openai))

      found = AgentChatClassSpec::ReplacedAgent.find(created.id.not_nil!)

      model_and_provider.call(found).should eq({openai, "openai", openai, "openai"})
    end

    it "uses a provider the caller also passes" do
      created = AgentChatClassSpec::ReplacedAgent.create!(model: "unlisted-model", provider: :openai, assume_model_exists: true)

      created.provider.should eq("openai")
      created.to_llm.provider.slug.should eq("openai")
    end

    it "does not apply options declared for the replaced model when creating" do
      created = AgentChatClassSpec.memory(AgentChatClassSpec::DeclaredWithOptionsAgent.create!(model: openai))

      model_and_provider.call(created).should eq({openai, "openai", openai, "openai"})
      created.assume_model_exists.should be_false
      AgentChatClassSpec.protocol(created).should be_nil
    end

    it "does not apply options declared for the replaced model when finding" do
      agent = AgentChatClassSpec::DeclaredWithOptionsAgent
      created = AgentChatClassSpec.memory(agent.create!(model: openai))

      found = AgentChatClassSpec.memory(agent.find(created.id.not_nil!))

      found.assume_model_exists.should be_nil
      AgentChatClassSpec.protocol(found).should be_nil
    end

    it "does not apply options declared for the replaced model when binding or syncing a record" do
      agent = AgentChatClassSpec::DeclaredWithOptionsAgent
      created = AgentChatClassSpec.memory(agent.create!(model: openai))

      bound = agent.new(chat: AgentChatClassSpec::MemoryChat.find(created.id.not_nil!)).chat
      synced = agent.sync_instructions(created.id.not_nil!)

      bound.@protocol.should be_nil
      AgentChatClassSpec.protocol(synced).should be_nil
    end

    it "does not apply options declared for the model a found record switched away from" do
      agent = AgentChatClassSpec::DeclaredWithOptionsAgent
      created = AgentChatClassSpec.memory(agent.create!).with_model(openai)

      found = agent.find(created.id.not_nil!)

      AgentChatClassSpec.protocol(created).should be_nil
      AgentChatClassSpec.protocol(found).should be_nil
    end

    it "keeps a protocol the caller passes alongside the model" do
      created = AgentChatClassSpec::DeclaredWithOptionsAgent.create!(model: openai, protocol: :chat_completions)

      AgentChatClassSpec.protocol(created).should eq("chat_completions")
    end

    it "drops the declared options when the caller passes the declared model" do
      AgentChatClassSpec.protocol(AgentChatClassSpec::DeclaredProtocolAgent.create!(model: openai)).should be_nil
    end

    it "does not apply a model block protocol when creating with a replacement" do
      created = AgentChatClassSpec::BlockProtocolAgent.create!(model: openai)

      created.provider.should eq("openai")
      AgentChatClassSpec.protocol(created).should be_nil
    end

    it "keeps an explicit nil protocol for the declared model" do
      AgentChatClassSpec.protocol(AgentChatClassSpec::DeclaredProtocolAgent.create!(protocol: nil)).should be_nil
    end

    it "applies declared options to a found record when the macro declares a Model" do
      declared = AgentChatClassSpec::DeclaredModelAgent
      declared.model(CrystalLLM::Models.find(openai, provider: :openai), protocol: :chat_completions)
      created = AgentChatClassSpec::MemoryChat.create!(model: openai, provider: "openai", protocol: nil,
        assume_model_exists: false)

      AgentChatClassSpec.protocol(declared.find(created.id.not_nil!)).should eq("chat_completions")
    end

    it "applies declared options to a found alias record missing from the registry" do
      declared = AgentChatClassSpec::AliasAgent
      created = declared.create!
      created.model_id.should eq("anthropic/claude-sonnet-5")
      AgentChatClassSpec.use_registry(with_alias_target: false)

      AgentChatClassSpec.memory(declared.find(AgentChatClassSpec.memory(created).id.not_nil!)).assume_model_exists
        .should be_true
    end

    it "does not match a pending record to an alias on another provider" do
      declared = AgentChatClassSpec::PendingAliasAgent
      record = AgentChatClassSpec::MemoryChat.new(model_id: "anthropic.claude-opus-4-1-20250805-v1:0")

      declared.sync_instructions(record).protocol.should be_nil
    end

    it "keeps a protocol the caller passes for the declared model" do
      created = AgentChatClassSpec::DeclaredProtocolAgent.create!(protocol: :chat_completions)

      AgentChatClassSpec.protocol(created).should eq("chat_completions")
    end

    it "applies declared options to a found record whose model is an alias of the declared one" do
      declared = AgentChatClassSpec::AliasProtocolAgent
      created = AgentChatClassSpec.memory(declared.create!)

      found = declared.find(created.id.not_nil!)

      found.model_id.should eq("anthropic/claude-sonnet-5")
      AgentChatClassSpec.protocol(found).should eq("chat_completions")
    end

    it "keeps a declared provider when the agent declares no model" do
      created = AgentChatClassSpec::ProviderOnlyAgent.create!(model: "unlisted-model")

      created.provider.should eq("openai")
      created.to_llm.provider.slug.should eq("openai")
    end
  end

  it "raises when .sync_instructions is used without chat_class" do
    expect_raises(ArgumentError, /chat_class must be configured/) do
      AgentChatClassSpec::PlainAgent.sync_instructions(1)
    end
  end
end
