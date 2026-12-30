# ported from spec/ruby_llm/agent_dsl_spec.rb @ ruby_llm 2.3.0. Each
# upstream `Class.new(RubyLLM::Agent)` is a named class; declarations an
# example makes at run time are made on a class of its own. Chats are built
# on the models upstream names, with placeholder keys, and send nothing.
# Instance variables upstream reads are the Chat's readers. Owners are
# values including `Accounting::Usage::Owner` where upstream uses Symbols,
# and a `chat_class` names a minimal `Agent::ChatRecord`, its class
# resolved when the program compiles.
#
# Divergences in what is asserted: a `-> { }` given to `context` is kept as
# a Deferred, not the Proc itself, and a chat built with the class shows the
# context it resolves to (upstream calls the private `resolved_context`);
# a model block is a Deferred, not a Proc; `partition_inputs` is
# `__agent_take_inputs`, given `provider:` where upstream gives
# `temperature:`, which is not a chat keyword here (it does not compile);
# the protocol a replaced model declared is gone when the chat renders
# OpenAI's Responses payload, as there is no protocol reader; and
# "resolves a chat model named as a string" / "forgets the resolved class"
# check the class the declaration matches, as there is no
# `resolved_chat_class`.
#
# Not ported: "rejects a block where a declaration would ignore it" (a
# block given to `file_store` or `skills` does not compile;
# `code_execution` needs CodeExecution), "rejects a context object combined
# with a configuration block" (does not compile), the `have_received`
# halves of "does not build runtime context for static or missing
# contexts" (the rest is ported: it stubs methods on objects at run time),
# and "falls back to a generic directory for anonymous agents"
# (every Crystal class has a name).

require "./spec_helper"

module AgentDSLSpec
  class EchoTool < CrystalLLM::Tool
    description "Echoes"

    def self.tool_name : String
      "echo"
    end

    def execute
      "echo"
    end
  end

  class Server < CrystalLLM::MCP
  end

  class Account
    include CrystalLLM::Accounting::Usage::Owner

    getter name : String

    def initialize(@name : String)
    end

    def ==(other : Account) : Bool
      name == other.name
    end

    def to_s(io : IO) : Nil
      io << name
    end
  end

  HOUSE = Account.new("house")

  # A record of a persisted chat, as little as `chat_class` needs.
  class FakeRecord
    include CrystalLLM::Agent::ChatRecord

    def self.create(*, model : String?, provider : String?, protocol : String?, assume_model_exists : Bool) : self
      new
    end

    def self.create!(*, model : String?, provider : String?, protocol : String?, assume_model_exists : Bool) : self
      new
    end

    def self.find(id) : self
      new
    end

    def to_llm : CrystalLLM::Chat
      raise "not built"
    end

    def persisted? : Bool
      true
    end

    def model_id : String?
    end

    def provider : String?
    end

    property protocol : String?

    def assume_model_exists=(value : Bool)
    end

    def with_instructions(instructions : String?, *, append : Bool,
                          cache_until_here : Bool | Hash(String, JSON::Any), persist : Bool)
    end

    def system_instructions_persisted?(instructions : Array({String, Bool | Hash(String, JSON::Any)})) : Bool
      false
    end
  end

  class ConfiguredAgent < CrystalLLM::Agent
    model "gpt-5.4-nano", provider: :openai
    temperature 0.4
    max_output_tokens 128
    thinking effort: :low
    citations
    caching ttl: "1h"
    provider_options top_p: 0.9
    headers({"X-Test" => "1"})
    end_user "tenant-42"
    compaction at: 50_000
    context_budget per_result: 0.25, per_request: 0.7
  end

  class ConfiguredChild < ConfiguredAgent
  end

  class BareAgent < CrystalLLM::Agent
  end

  class ModelOptionsAgent < CrystalLLM::Agent
    model provider: :openai, assume_model_exists: true
  end

  class CachingBlockAgent < CrystalLLM::Agent
    class_property value : Bool | CrystalLLM::CachedContent | Hash(String, String) = true
    model "gpt-5.4-nano", provider: :openai
    caching { CachingBlockAgent.value }
  end

  class DescribedParent < CrystalLLM::Agent
    description "Researches flights"
  end

  class CharterAgent < DescribedParent
  end

  class PrivateFlightAgent < DescribedParent
    description "Researches private flights"
  end

  class DefaultCachingAgent < CrystalLLM::Agent
    model "gpt-5.4-nano", provider: :openai
    caching
  end

  class FeatureDefaultsAgent < CrystalLLM::Agent
    model "claude-sonnet-5", provider: :anthropic
    thinking
    citations
    compaction
  end

  class DisabledFeaturesAgent < CrystalLLM::Agent
    model "claude-sonnet-5", provider: :anthropic
    thinking false
    caching false
    compaction false
    citations false
  end

  class ThrowawayAgent < CrystalLLM::Agent
  end

  class BoundContextAgent < CrystalLLM::Agent
    model "gpt-5.4-nano", provider: :openai
  end

  class IsolatedContextAgent < CrystalLLM::Agent
    model "gpt-5.4-nano", provider: :openai

    context do |config|
      config.openai_api_key = "agent-key"
      config.openai_api_base = "https://example.com/v1"
    end
  end

  class IsolatedContextChild < IsolatedContextAgent
  end

  class ArgumentContextAgent < CrystalLLM::Agent
  end

  class ZeroArgumentContextAgent < CrystalLLM::Agent
    model "gpt-5.4-nano", provider: :openai
  end

  class MissingContextAgent < CrystalLLM::Agent
    model "gpt-5.4-nano", provider: :openai
  end

  class StaticContextAgent < CrystalLLM::Agent
    model "gpt-5.4-nano", provider: :openai
  end

  class DeferredToolsAgent < CrystalLLM::Agent
    model "gpt-5.4-nano", provider: :openai
    tools EchoTool, defer: true
  end

  class PlainToolsAgent < CrystalLLM::Agent
    model "gpt-5.4-nano", provider: :openai
    tools EchoTool
  end

  class DeferredToolsChild < DeferredToolsAgent
  end

  class DeferAloneChild < PlainToolsAgent
    tools defer: true
  end

  class MCPParent < CrystalLLM::Agent
    mcp Server
  end

  class MCPDeferChild < MCPParent
    mcp defer: true
  end

  class LambdaDeferAgent < CrystalLLM::Agent
    model "gpt-5.4-nano", provider: :openai
    inputs many : Bool
    tools EchoTool, defer: -> { many }
  end

  class TenantBlocksAgent < CrystalLLM::Agent
    model "gpt-5.4-nano", provider: :openai
    inputs :tenant

    caching { {ttl: tenant} }
    provider_options { {user: tenant} }
    headers { {"X-Tenant" => tenant} }
  end

  class QualityModelAgent < CrystalLLM::Agent
    inputs :quality

    model { quality == "high" ? "gpt-4.1-mini" : "gpt-5.4-nano" }
  end

  class QualityOptionsAgent < CrystalLLM::Agent
    inputs :quality

    model(provider: :openai) do
      quality == "high" ? "gpt-4.1-mini" : "gpt-5.4-nano"
    end
  end

  class AnthropicAgent < CrystalLLM::Agent
    model "claude-haiku-4-5", provider: :anthropic
  end

  class ProtocolDeclaredAgent < CrystalLLM::Agent
    model "unlisted-model", provider: :anthropic, protocol: :anthropic, assume_model_exists: true
  end

  # Whether a model block may run. A block that does nothing but raise
  # has type NoReturn, which the compiler cannot build a model from.
  class_getter? model_block_may_run = false

  class RaisingModelAgent < CrystalLLM::Agent
    model(provider: :anthropic) do
      raise "replaced model block ran" unless AgentDSLSpec.model_block_may_run?
      "claude-haiku-4-5"
    end
  end

  class ProviderOnlyAgent < CrystalLLM::Agent
    model provider: :openai, assume_model_exists: true
  end

  class UnlistedModelAgent < CrystalLLM::Agent
    model "unlisted-model", provider: :anthropic, assume_model_exists: true
  end

  class EndUserAgent < CrystalLLM::Agent
    model "gpt-5.4-nano", provider: :openai
    inputs :tenant

    end_user { "tenant-#{tenant}" }
  end

  class OwnerAgent < CrystalLLM::Agent
    model "gpt-5.4-nano", provider: :openai
    inputs account : Account?

    owner { account }
  end

  class OwnerChild < OwnerAgent
  end

  class FixedOwnerAgent < CrystalLLM::Agent
    model "gpt-5.4-nano", provider: :openai
    owner HOUSE
  end

  class OwnerFirstAgent < CrystalLLM::Agent
    model "gpt-5.4-nano", provider: :openai
    inputs account : Account?

    owner { account }
    instructions { "Help #{chat.owner}." }
  end

  class ClearingOwnerAgent < CrystalLLM::Agent
    inputs account : Account?

    owner { account }
  end

  class TimeoutContextAgent < CrystalLLM::Agent
    model "gpt-5.4-nano", provider: :openai
    inputs timeout : Int32

    context { CrystalLLM.context { |config| config.request_timeout = timeout } }
  end

  class ContextOnceAgent < CrystalLLM::Agent
    model "gpt-5.4-nano", provider: :openai

    class_property evaluations = 0

    context do
      ContextOnceAgent.evaluations += 1
      CrystalLLM.context
    end
  end

  class EmptyBlocksAgent < CrystalLLM::Agent
    model "gpt-5.4-nano", provider: :openai

    caching { nil }
    provider_options { {} of String => JSON::Any }
    headers { {} of String => String }
  end

  class InputsAgent < CrystalLLM::Agent
    model "gpt-5.4-nano", provider: :openai
    inputs :tenant
  end

  class NoChatClassAgent < CrystalLLM::Agent
  end

  class StringChatClassAgent < CrystalLLM::Agent
    chat_class "StringNamedChat"
  end

  class DeprecatedAliasAgent < CrystalLLM::Agent
  end

  class ForgetfulAgent < CrystalLLM::Agent
    chat_class "FirstChat"
  end

  class CopyParent < CrystalLLM::Agent
    model "gpt-5.4-nano", provider: :openai
    temperature 0.2
    citations
  end

  class CopyChild < CopyParent
  end

  class InstructionParent < CrystalLLM::Agent
    instructions "Be terse.", cache_until_here: true
  end

  class InstructionChild < InstructionParent
  end

  class KeepOutParent < CrystalLLM::Agent
    instructions "Be terse."
  end

  class KeepOutChild < KeepOutParent
    instructions "Answer in French.", append: true
  end

  def self.configure : Nil
    CrystalLLM::Provider.register(:openai, CrystalLLM::Providers::OpenAI)
    CrystalLLM::Provider.register(:anthropic, CrystalLLM::Providers::Anthropic)
    CrystalLLM.config.openai_api_key = "test"
    CrystalLLM.config.anthropic_api_key = "test"
  end
end

# Named as upstream's `stub_const` names them.
private class StringNamedChat < AgentDSLSpec::FakeRecord
end

private class FirstChat < AgentDSLSpec::FakeRecord
end

private class SecondChat < AgentDSLSpec::FakeRecord
end

private module Support
  class BillingAgent < CrystalLLM::Agent
  end
end

# Counts the contexts chats are moved to.
module AgentDSLSpec
  class_property rebinds = 0
end

class CrystalLLM::Chat
  def with_context(context : CrystalLLM::Context?) : self
    AgentDSLSpec.rebinds += 1
    previous_def
  end
end

describe CrystalLLM::Agent do
  before_each { AgentDSLSpec.configure }

  describe "configuration readers" do
    it "returns what each macro was given" do
      agent_class = AgentDSLSpec::ConfiguredAgent

      agent_class.model.should eq({"model" => "gpt-5.4-nano", "provider" => "openai"})
      agent_class.temperature.should eq(0.4)
      agent_class.max_output_tokens.should eq(128)
      agent_class.provider_options.should eq({"top_p" => JSON::Any.new(0.9)})
      agent_class.headers.should eq({"X-Test" => "1"})
      agent_class.end_user.should eq("tenant-42")
    end

    it "defaults the collection macros to empty" do
      bare = AgentDSLSpec::BareAgent

      bare.model.should eq({} of String => CrystalLLM::Agent::ChatOption)
      bare.temperature.should be_nil
      bare.provider_options.should eq({} of String => JSON::Any)
      bare.headers.should eq({} of String => String)
      bare.end_user.should be_nil
      bare.context.should be_nil
      AgentDSLSpec::BareAgent.chat_class.should be_nil
    end

    it "accepts model options without a model id" do
      AgentDSLSpec::ModelOptionsAgent.model.should eq({"provider" => "openai", "assume_model_exists" => true})
    end

    it "applies the configured options to a new chat" do
      chat = AgentDSLSpec::ConfiguredAgent.chat

      chat.temperature.should eq(0.4)
      chat.max_output_tokens.should eq(128)
      chat.citations.should be_true
      chat.caching.should eq({"ttl" => JSON::Any.new("1h")})
      chat.provider_options.should eq({"top_p" => JSON::Any.new(0.9)})
      chat.headers.should eq({"X-Test" => "1"})
      chat.thinking.not_nil!["effort"].should eq("low")
      chat.end_user.should eq("tenant-42")
      chat.compaction.should eq(JSON.parse(%({"at": 50000})).as_h)
      chat.context_budget.should eq(JSON.parse(%({"per_result": 0.25, "per_request": 0.7})).as_h)
    end

    it "inherits the context budget and rejects shares outside zero to one" do
      AgentDSLSpec::ConfiguredChild.chat.context_budget
        .should eq(JSON.parse(%({"per_result": 0.25, "per_request": 0.7})).as_h)
      agent_class = AgentDSLSpec::ThrowawayAgent
      expect_raises(ArgumentError) { agent_class.context_budget(per_request: 2) }
    end

    it "enables provider-default caching without options" do
      AgentDSLSpec::DefaultCachingAgent.chat.caching.should eq({} of String => JSON::Any)
    end

    it "enables feature defaults without options" do
      chat = AgentDSLSpec::FeatureDefaultsAgent.chat

      chat.render["thinking"].should eq({"type" => "adaptive"})
      chat.citations.should be_true
      chat.compaction.should eq({} of String => JSON::Any)
    end

    it "disables features with false" do
      chat = AgentDSLSpec::DisabledFeaturesAgent.chat

      chat.render["thinking"].should eq({"type" => "disabled"})
      chat.caching.should be_false
      chat.compaction.should be_false
      chat.citations.should be_false
    end

    it "rejects nil feature declarations" do
      agent_class = AgentDSLSpec::ThrowawayAgent

      expect_raises(ArgumentError) { agent_class.thinking(nil) }
      expect_raises(ArgumentError) { agent_class.caching(nil) }
      expect_raises(ArgumentError) { agent_class.compaction(nil) }
      expect_raises(ArgumentError) { agent_class.citations(nil) }
      expect_raises(ArgumentError) { agent_class.thinking(effort: nil) }
    end

    it "does not carry verb aliases" do
      agent = AgentDSLSpec::BareAgent

      agent.responds_to?(:think).should be_false
      agent.responds_to?(:cache).should be_false
      agent.responds_to?(:compact).should be_false
      agent.responds_to?(:cite).should be_false
    end

    it "binds a configured context to the chat it builds" do
      context = CrystalLLM.context { |config| config.request_timeout = 42 }
      agent = AgentDSLSpec::BoundContextAgent
      agent.context(context)

      agent.context.should be(context)
      agent.chat.provider.config.request_timeout.should eq(42)
    end

    it "does not rebind a chat already built with the resolved context" do
      context = CrystalLLM.context { |config| config.request_timeout = 42 }
      agent = AgentDSLSpec::BoundContextAgent
      agent.context(context)
      AgentDSLSpec.rebinds = 0

      agent.chat.context.should be(context)
      agent.new.chat.context.should be(context)

      AgentDSLSpec.rebinds.should eq(0)
    end

    it "builds an isolated context from a configuration block" do
      CrystalLLM.config.openai_api_key = nil
      agent = AgentDSLSpec::IsolatedContextAgent

      agent.chat.provider.config.openai_api_key.should eq("agent-key")
      agent.context.as(CrystalLLM::Context).config.openai_api_base.should eq("https://example.com/v1")
      CrystalLLM.config.openai_api_key.should be_nil
      AgentDSLSpec::IsolatedContextChild.context.should be(agent.context)
    end

    it "rejects context Procs that require arguments" do
      agent = AgentDSLSpec::ArgumentContextAgent
      error = "context Proc must accept zero arguments"

      expect_raises(ArgumentError, error) { agent.context(->(config : CrystalLLM::Configuration) { config }) }
      expect_raises(ArgumentError, error) { agent.context(Proc(CrystalLLM::Configuration, Nil).new { |_config| nil }) }
      agent.context.should be_nil
    end

    it "accepts zero-argument context Procs" do
      context = CrystalLLM.context
      deferred = -> { context }
      agent = AgentDSLSpec::ZeroArgumentContextAgent

      agent.context(deferred)

      agent.context.should be_a(CrystalLLM::Agent::Deferred(CrystalLLM::Context?))
      agent.chat.context.should be(context)
    end

    it "does not build runtime context for static or missing contexts" do
      bare = AgentDSLSpec::MissingContextAgent
      configured = AgentDSLSpec::StaticContextAgent
      context = CrystalLLM.context

      configured.context(context)

      bare.chat.context.should be_nil
      configured.chat.context.should be(context)
    end
  end

  describe "tools with defer:" do
    it "defers the declared tools on the chat it builds" do
      AgentDSLSpec::DeferredToolsAgent.chat.deferred_tools.keys.should eq(["echo"])
    end

    it "registers them as ordinary tools by default" do
      AgentDSLSpec::PlainToolsAgent.chat.deferred_tools.should be_empty
    end

    it "inherits the setting" do
      AgentDSLSpec::DeferredToolsChild.chat.deferred_tools.keys.should eq(["echo"])
    end

    it "defers tools a parent declared when given defer: alone" do
      AgentDSLSpec::DeferAloneChild.chat.deferred_tools.keys.should eq(["echo"])
    end

    it "keeps a parent's MCP servers when given defer: alone" do
      child = AgentDSLSpec::MCPDeferChild

      child.mcp.should eq([AgentDSLSpec::Server])
      child.mcp_defer.should be_true
    end

    it "decides when the chat is built from a lambda" do
      agent = AgentDSLSpec::LambdaDeferAgent

      agent.chat(many: true).deferred_tools.keys.should eq(["echo"])
      agent.chat(many: false).deferred_tools.should be_empty
    end
  end

  describe "deferred configuration blocks" do
    it "evaluates caching, provider options and headers when the chat is built" do
      chat = AgentDSLSpec::TenantBlocksAgent.chat(tenant: "acme")

      chat.caching.should eq({"ttl" => JSON::Any.new("acme")})
      chat.provider_options.should eq({"user" => JSON::Any.new("acme")})
      chat.headers.should eq({"X-Tenant" => "acme"})
    end

    it "accepts every caching value from a block that Chat#with_caching accepts" do
      cache = CrystalLLM::CachedContent.new(name: "cachedContents/abc123")
      build = ->(value : Bool | CrystalLLM::CachedContent | Hash(String, String)) do
        AgentDSLSpec::CachingBlockAgent.value = value
        AgentDSLSpec::CachingBlockAgent.chat.caching
      end

      build.call(true).should eq({} of String => JSON::Any)
      build.call(cache).should eq(CrystalLLM.chat(model: "gpt-5.4-nano", provider: :openai).with_caching(cache).caching)
      build.call(false).should be_false
      build.call({"ttl" => "1h"}).should eq({"ttl" => JSON::Any.new("1h")})
    end

    it "picks the model when the chat is built" do
      agent = AgentDSLSpec::QualityModelAgent

      agent.chat(quality: :high).model.id.should eq("gpt-4.1-mini")
      agent.chat(quality: :low).model.id.should eq("gpt-5.4-nano")
    end

    it "keeps the model options alongside a model block" do
      agent = AgentDSLSpec::QualityOptionsAgent

      agent.model["provider"].should eq("openai")
      agent.model["model"].should be_a(CrystalLLM::Agent::Deferred(CrystalLLM::Agent::ModelValue))
      agent.chat(quality: :high).model.id.should eq("gpt-4.1-mini")
    end

    it "picks the model for agent instances too" do
      agent = AgentDSLSpec::QualityModelAgent

      agent.new(quality: :high).model.id.should eq("gpt-4.1-mini")
      agent.new(inputs: {quality: :low}).model.id.should eq("gpt-5.4-nano")
    end

    describe "when the caller passes a model" do
      it "replaces the declared model and its provider on a built chat" do
        chat = AgentDSLSpec::AnthropicAgent.chat(model: "gpt-5.6-luna")

        [chat.model.id, chat.provider.slug].should eq(["gpt-5.6-luna", "openai"])
      end

      it "replaces the declared model and its provider on an agent instance" do
        built = AgentDSLSpec::AnthropicAgent.new(model: "gpt-5.6-luna")

        [built.model.id, built.provider.slug].should eq(["gpt-5.6-luna", "openai"])
      end

      it "uses a provider the caller also passes" do
        chat = AgentDSLSpec::AnthropicAgent.chat(model: "unlisted-model", provider: :openai, assume_model_exists: true)

        [chat.model.id, chat.provider.slug].should eq(["unlisted-model", "openai"])
      end

      it "drops the protocol and registry options declared for the replaced model" do
        chat = AgentDSLSpec::ProtocolDeclaredAgent.chat(model: "gpt-5.6-luna")

        [chat.model.id, chat.provider.slug].should eq(["gpt-5.6-luna", "openai"])
        chat.render.has_key?("input").should be_true
      end

      it "does not run a model block" do
        AgentDSLSpec::RaisingModelAgent.chat(model: "gpt-5.6-luna").provider.slug.should eq("openai")
      end

      it "keeps a declared provider when the agent declares no model" do
        chat = AgentDSLSpec::ProviderOnlyAgent.chat(model: "unlisted-model")

        [chat.model.id, chat.provider.slug].should eq(["unlisted-model", "openai"])
      end
    end

    it "keeps the declared model when the caller passes only a provider" do
      chat = AgentDSLSpec::UnlistedModelAgent.chat(provider: :openai)

      [chat.model.id, chat.provider.slug].should eq(["unlisted-model", "openai"])
    end

    it "resolves the safety identifier from the agent inputs" do
      AgentDSLSpec::EndUserAgent.chat(tenant: "acme").end_user.should eq("tenant-acme")
    end

    it "sets the owner, from a value or a block evaluated with the agent inputs, inherited by subclasses" do
      agent = AgentDSLSpec::OwnerAgent
      fixed = AgentDSLSpec::FixedOwnerAgent

      agent.chat(account: AgentDSLSpec::Account.new("acme")).owner.should eq(AgentDSLSpec::Account.new("acme"))
      AgentDSLSpec::OwnerChild.new(account: AgentDSLSpec::Account.new("globex")).owner
        .should eq(AgentDSLSpec::Account.new("globex"))
      fixed.chat.owner.should eq(AgentDSLSpec::HOUSE)
      fixed.owner.should eq(AgentDSLSpec::HOUSE)
    end

    it "sets the owner before the blocks that read it" do
      AgentDSLSpec::OwnerFirstAgent.chat(account: AgentDSLSpec::Account.new("acme")).messages.first.content
        .should eq("Help acme.")
    end

    it "clears the owner when its block returns nil, and leaves it alone when no owner is declared" do
      chat = CrystalLLM.chat(model: "gpt-5.4-nano").with_owner(AgentDSLSpec::Account.new("alice"))

      AgentDSLSpec::BareAgent.new(chat: chat).owner.should eq(AgentDSLSpec::Account.new("alice"))
      AgentDSLSpec::ClearingOwnerAgent.new(chat: chat, account: nil).owner.should be_nil
    end

    it "resolves a context block from agent inputs before building the chat" do
      chat = AgentDSLSpec::TimeoutContextAgent.chat(timeout: 42)

      chat.provider.config.request_timeout.should eq(42)
    end

    it "resolves a context block for agent instances" do
      AgentDSLSpec::TimeoutContextAgent.new(timeout: 42).chat.provider.config.request_timeout.should eq(42)
    end

    it "evaluates a context block once when building an agent chat" do
      AgentDSLSpec::ContextOnceAgent.evaluations = 0

      AgentDSLSpec::ContextOnceAgent.chat

      AgentDSLSpec::ContextOnceAgent.evaluations.should eq(1)
    end

    it "leaves the chat alone when a block returns nothing" do
      chat = AgentDSLSpec::EmptyBlocksAgent.chat

      chat.caching.should be_nil
      chat.provider_options.should eq({} of String => JSON::Any)
      chat.headers.should eq({} of String => String)
    end
  end

  describe "inputs" do
    it "separates declared inputs from chat options" do
      agent = AgentDSLSpec::InputsAgent

      agent.inputs.should eq(["tenant"])
      instance = agent.new
      instance.__agent_take_inputs({tenant: "acme", provider: "openai"}).should eq({"provider" => "openai"})
      instance.tenant.should eq("acme")
    end
  end

  describe "Rails mode" do
    it "requires a chat model for find" do
      agent = AgentDSLSpec::NoChatClassAgent

      expect_raises(ArgumentError, "chat_class must be configured to use find") { agent.find(1) }
    end

    it "requires a chat model for create" do
      agent = AgentDSLSpec::NoChatClassAgent

      expect_raises(ArgumentError, "chat_class must be configured to use create/create!") { agent.create }
      expect_raises(ArgumentError, "chat_class must be configured to use create/create!") { agent.create! }
    end

    it "resolves a chat model named as a string" do
      chat_class = AgentDSLSpec::StringChatClassAgent.chat_class.not_nil!

      chat_class.declared.should eq("StringNamedChat")
      chat_class.matches?(StringNamedChat.new).should be_true
    end

    it "keeps chat_model as a deprecated alias of chat_class" do
      output = capture_log do
        AgentDSLSpec::DeprecatedAliasAgent.chat_model "StringNamedChat"

        AgentDSLSpec::DeprecatedAliasAgent.chat_model.not_nil!.declared.should eq("StringNamedChat")
      end

      AgentDSLSpec::DeprecatedAliasAgent.chat_class.not_nil!.declared.should eq("StringNamedChat")
      output.scan("Agent.chat_model is deprecated and will be removed in CrystalLLM 3.0. Use Agent.chat_class instead.")
        .size.should eq(2)
    end

    it "forgets the resolved class when the configured one changes" do
      AgentDSLSpec::ForgetfulAgent.chat_class.not_nil!.matches?(FirstChat.new).should be_true

      AgentDSLSpec::ForgetfulAgent.chat_class "SecondChat"

      chat_class = AgentDSLSpec::ForgetfulAgent.chat_class.not_nil!
      chat_class.matches?(SecondChat.new).should be_true
      chat_class.matches?(FirstChat.new).should be_false
    end
  end

  describe "inheritance" do
    it "copies configuration that cannot be duplicated" do
      parent = AgentDSLSpec::CopyParent
      child = AgentDSLSpec::CopyChild

      child.temperature.should eq(0.2)
      child.chat.citations.should be_true
      child.model.should eq({"model" => "gpt-5.4-nano", "provider" => "openai"})
      child.model.should_not be(parent.model)
    end

    it "copies the description, which a subclass can replace" do
      AgentDSLSpec::CharterAgent.to_tool.description.should eq("Researches flights")
      {AgentDSLSpec::PrivateFlightAgent.description, AgentDSLSpec::DescribedParent.description}
        .should eq({"Researches private flights", "Researches flights"})
    end

    it "copies instruction declarations with their options" do
      parent = AgentDSLSpec::InstructionParent
      child = AgentDSLSpec::InstructionChild

      child.instructions.should eq(parent.instructions)
      child.instructions.first.cache_until_here.should be_true
    end

    it "keeps a subclass declaration out of the parent" do
      AgentDSLSpec::KeepOutParent.instructions.size.should eq(1)
      AgentDSLSpec::KeepOutChild.instructions.map(&.value).should eq(["Answer in French."])
    end
  end

  describe "prompt paths" do
    it "underscores the class name into a prompt directory" do
      Support::BillingAgent.prompt_agent_path.should eq("support/billing_agent")
    end
  end
end
