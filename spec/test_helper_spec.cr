# ported from spec/ruby_llm/test_helper_spec.rb @ ruby_llm 2.2.3
require "./spec_helper"
require "../src/crystal_llm/test_helper"

# ruby_llm's spec includes the helper in its example group; a Crystal spec
# has no example classes, so a module includes it here, which registers
# the hook that clears the script after each example.
private module Helpers
  include CrystalLLM::TestHelper
  extend self
end

private MODEL = "claude-haiku-4-5"

private class Weather < CrystalLLM::Tool
  description "Looks up the weather"

  def execute(city : String)
    "Sunny in #{city}"
  end
end

private class SpecLedger < CrystalLLM::Accounting::Usage::Ledger
  getter entries = [] of CrystalLLM::Accounting::Usage::Entry

  def record(entry : CrystalLLM::Accounting::Usage::Entry) : Nil
    @entries << entry
  end
end

# A provider of an application, defined outside `CrystalLLM`, that needs
# an API key. It subclasses `Provider` itself: a spec subclass of a
# concrete provider class would turn that class into a virtual type for
# the whole suite.
private abstract class SpecKeyedProvider < CrystalLLM::Provider
  def self.configuration_requirements : Array(String)
    %w[anthropic_api_key]
  end

  def api_base : String
    "http://127.0.0.1:9/v1"
  end
end

# One with defaulted instance variables and its own `initialize` and
# `complete`, both of which call `super`.
private class WrappingProvider < SpecKeyedProvider
  protocol :anthropic, CrystalLLM::Protocols::Anthropic

  getter calls = 0
  getter? built = false

  def initialize(config : CrystalLLM::Configuration)
    super
    @built = true
  end

  def complete(messages : Array(CrystalLLM::Message), **options) : CrystalLLM::Message
    @calls += 1
    super
  end
end

# One whose `complete` answers by itself, never calling `super`.
private class OwnReplyProvider < SpecKeyedProvider
  protocol :anthropic, CrystalLLM::Protocols::Anthropic

  def complete(messages : Array(CrystalLLM::Message), **options) : CrystalLLM::Message
    CrystalLLM::Message.new(role: :assistant, content: "Its own reply")
  end
end

private def register_providers : Nil
  CrystalLLM::Provider.register(:anthropic, CrystalLLM::Providers::Anthropic)
  CrystalLLM::Provider.register(:azure, CrystalLLM::Providers::Azure)
  CrystalLLM::Provider.register(:bedrock, CrystalLLM::Providers::Bedrock)
  CrystalLLM::Provider.register(:wrapping, WrappingProvider)
  CrystalLLM::Provider.register(:own_reply, OwnReplyProvider)
end

private def chat : CrystalLLM::Chat
  CrystalLLM.chat(model: MODEL, provider: :anthropic)
end

describe CrystalLLM::TestHelper do
  before_each do
    register_providers
    CrystalLLM.config.anthropic_api_key = nil
  end

  it "answers from the script, with no provider and no key" do
    Helpers.stub_replies "Hello there"

    chat.ask("Hi").content.should eq("Hello there")
  end

  # Azure needs its endpoint before a request can even be built.
  it "answers on azure, which checks its own credentials" do
    CrystalLLM.config.azure_api_base = "https://crystalllm.services.ai.azure.com"
    Helpers.stub_replies "Hello"
    azure = CrystalLLM.chat(model: "gpt-4o", provider: :azure, assume_model_exists: true)

    azure.ask("Hi").content.should eq("Hello")
  end

  it "answers on bedrock, which checks its own credentials" do
    Helpers.stub_replies "Hello"
    bedrock = CrystalLLM.chat(model: "amazon.nova-lite-v1:0", provider: :bedrock, assume_model_exists: true)

    bedrock.ask("Hi").content.should eq("Hello")
  end

  # ruby_llm prepends the stub to `Provider`, so a subclass's own
  # `initialize` and `complete` run first and reach it through `super`.
  it "answers for a provider subclass that calls super" do
    Helpers.stub_replies "Hello"
    conversation = CrystalLLM.chat(model: MODEL, provider: :wrapping, assume_model_exists: true)
    provider = conversation.provider.as(WrappingProvider)

    conversation.ask("Hi").content.should eq("Hello")
    provider.built?.should be_true
    provider.calls.should eq(1)
  end

  it "leaves a provider subclass that answers by itself alone" do
    Helpers.stub_replies "Hello"
    conversation = CrystalLLM.chat(model: MODEL, provider: :own_reply, assume_model_exists: true)

    conversation.ask("Hi").content.should eq("Its own reply")
  end

  it "checks a provider subclass's configuration once cleared" do
    expect_raises(CrystalLLM::ConfigurationError) do
      CrystalLLM.chat(model: MODEL, provider: :wrapping, assume_model_exists: true)
    end
  end

  it "leaves other operations their connection" do
    Helpers.stub_replies "Hello"

    chat.provider.connection.should be_a(CrystalLLM::Transport::Connection)
  end

  it "streams word by word" do
    Helpers.stub_replies "Hello there friend"
    chunks = [] of String?
    conversation = chat

    conversation.ask("Hi") { |chunk| chunks << chunk.content }

    chunks.should eq(["Hello ", "there ", "friend"])
    conversation.messages.last.content.should eq("Hello there friend")
  end

  it "reports the cost on the reply and in the chat" do
    Helpers.stub_replies "Hello", cost: 0.25
    conversation = chat

    conversation.ask("Hi").cost.total.should eq(0.25)
    conversation.cost.total.should eq(0.25)
  end

  it "answers in order and repeats the last reply" do
    Helpers.stub_replies "One", "Two"
    conversation = chat

    Array.new(3) { conversation.ask("Hi").content }.should eq(%w[One Two Two])
  end

  it "lets a stream be cancelled, keeping what it showed" do
    Helpers.stub_replies "one two three four five six seven eight", interval: 0.05
    conversation = chat
    seen = Channel(Nil).new(10)
    spawn do
      seen.receive
      conversation.cancel
    end

    expect_raises(CrystalLLM::CancelledError) do
      conversation.ask("Hi") { |chunk| seen.send(nil) if chunk.content }
    end

    reply = conversation.messages.last
    reply.cancelled?.should be_true
    reply.content.to_s.should_not contain("eight")
  end

  it "scripts a tool call that the loop runs" do
    Helpers.stub_replies Helpers.tool_call(:weather, city: "Berlin"), "It is sunny."
    conversation = chat.with_tools(Weather)

    reply = conversation.ask("Weather?")

    reply.content.should eq("It is sunny.")
    conversation.messages.find!(&.tool_result?).content.should eq("Sunny in Berlin")
  end

  it "fails a request with a scripted exception" do
    Helpers.stub_replies CrystalLLM::ServerError.new("The provider is down")

    expect_raises(CrystalLLM::ServerError, "The provider is down") { chat.ask("Hi") }
  end

  # ruby_llm asks a persisted Rails chat in a thread and sums its usage
  # records; here a fiber asks, and the usage ledger records the cost.
  it "works across fibers and writes the ledger" do
    ledger = SpecLedger.new
    CrystalLLM::Accounting::Usage.ledger = ledger
    Helpers.stub_replies "Saved", cost: 0.5
    conversation = chat
    done = Channel(Nil).new

    spawn do
      conversation.ask("Hi")
      done.send(nil)
    end
    done.receive

    conversation.messages.last.content.should eq("Saved")
    ledger.entries.sum { |entry| entry.cost.total || 0.0 }.should eq(0.5)
  end

  it "goes back to the real provider once cleared" do
    Helpers.stub_replies "Hello"
    CrystalLLM::TestHelper::Script.clear

    expect_raises(CrystalLLM::ConfigurationError) { chat }
  end

  it "can be called on the module" do
    CrystalLLM::TestHelper.stub_replies "Hello", interval: 1.millisecond

    CrystalLLM::TestHelper::Script.active?.should be_true
    CrystalLLM::TestHelper.tool_call("lookup").arguments.should be_empty
  end

  it "clears the script after each example through its hook" do
    CrystalLLM::TestHelper::Script.active?.should be_false
  end
end
