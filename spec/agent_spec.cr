# ported from spec/ruby_llm/agent_spec.rb @ ruby_llm 2.2.3. Upstream tags
# the file live, but only "can ask using the first configured chat model"
# calls a provider; here the scripted provider answers it. The other
# examples build chats on the models upstream names, with placeholder keys,
# and send nothing. Each upstream `Class.new(RubyLLM::Agent)` is a named
# class, and the conventional prompts are fixtures under
# spec/fixtures/prompts. Where upstream wraps a duck-typed fake chat, the
# agent wraps a real Chat: the delegated callbacks are registered on it and
# run (before_request where the provider would run it), the delegated
# count_tokens reaches its provider, and each delegation returns that chat.
# The protocol a chat was built with has no reader, so the scripted
# provider shows the one it received; a stubbed registry
# lookup is a registry holding the priced model.
#
# Not ported: "does not load a conventional prompt implicitly for anonymous
# agents" (every Crystal class has a name) and "rejects an unknown fallback
# option when the class is defined" (an unknown keyword does not compile).

require "./spec_helper"
require "./support/chat_helpers"

CrystalLLM::Prompt.add_root "spec/fixtures/prompts/app"
CrystalLLM::Prompt.add_root "spec/fixtures/prompts/engine"

module AgentSpec
  class EchoTool < CrystalLLM::Tool
    description "Echoes"

    def self.tool_name : String
      "echo_tool"
    end

    def execute
      "echo"
    end
  end

  class ProgressProbe < CrystalLLM::Tool
    description "Reports progress while it works"

    def self.tool_name : String
      "progress_probe"
    end

    def execute
      progress "Working"
      "done"
    end
  end

  class PlainChatAgent < CrystalLLM::Agent
    model "gpt-5.4-nano"
    inputs :display_name
    instructions { "Hello #{display_name}" }
    tools { [EchoTool.new] }
    tool_options choice: :required, calls: :one
    caching { {ttl: "1h"} }
    provider_options { {max_tokens: 12} }
  end

  class MaxOutputTokensAgent < CrystalLLM::Agent
    model "gpt-5.4-nano"
    max_output_tokens 1000
  end

  class ToolOptionsAgent < CrystalLLM::Agent
    model "gpt-5.4-nano"
    tools EchoTool.new
    tool_options choice: :required, calls: :one, concurrency: :fibers
  end

  class Researcher < CrystalLLM::Agent
    provider_tools :web_search
  end

  class Editor < CrystalLLM::Agent
    provider_tools web_search: {max_uses: 2}
  end

  class ProtocolAgent < CrystalLLM::Agent
    model "scripted-1", protocol: :chat
  end

  class DeferredToolOptionsAgent < CrystalLLM::Agent
    model "gpt-5.4-nano"
    tools EchoTool.new
    tool_options { {calls: :one} }
  end

  class ModelReaderAgent < CrystalLLM::Agent
    model "gpt-5.4-nano", provider: :openai
  end

  class ChatClassNameAgent < CrystalLLM::Agent
    model "gpt-5.4-nano"
    instructions { chat.class.name }
  end

  class OptionHashesAgent < CrystalLLM::Agent
    model "gpt-5.4-nano"
    thinking({"effort" => :high})
    caching({"ttl" => "1h"})
  end

  class DefaultCachingAgent < CrystalLLM::Agent
    model "gpt-5.4-nano"
    caching
  end

  class UncachedAgent < CrystalLLM::Agent
    model "gpt-5.4-nano"
  end

  class DisabledCachingAgent < CrystalLLM::Agent
    model "gpt-5.4-nano"
    caching { {retention: "24h"} }
  end

  class ThinkingAgent < CrystalLLM::Agent
    model "gpt-5.4-nano"
    thinking effort: :low
  end

  class MissingPromptAgent < CrystalLLM::Agent
    model "gpt-5.4-nano"
    instructions { prompt("instructions") }
  end

  class SchemaDSLAgent < CrystalLLM::Agent
    model "gpt-5.4-nano"
    schema do
      string :verdict, enum: %w[pass revise]
      string :feedback
    end
  end

  class LambdaSchemaAgent < CrystalLLM::Agent
    model "gpt-5.4-nano"
    inputs strict : Bool

    schema -> {
      if strict
        {
          type:                 "object",
          properties:           {answer: {type: "string"}},
          required:             ["answer"],
          additionalProperties: false,
        }
      end
    }
  end

  class FallbackAgent < CrystalLLM::Agent
    model "gpt-5.4-nano"
  end

  class FallbackParent < CrystalLLM::Agent
    model "gpt-5.4-nano"
    fallbacks "gpt-4.1-mini", on: CrystalLLM::ServiceUnavailableError
  end

  class FallbackChild < FallbackParent
  end

  class FallbackOptionsAgent < CrystalLLM::Agent
    model "gpt-5.4-nano"
  end

  class BareAgent < CrystalLLM::Agent
  end

  def self.configure : Nil
    CrystalLLM::Provider.register(:openai, CrystalLLM::Providers::OpenAI)
    CrystalLLM::Provider.register(:anthropic, CrystalLLM::Providers::Anthropic)
    CrystalLLM.config.openai_api_key = "test"
    CrystalLLM.config.anthropic_api_key = "test"
  end

  # The registry upstream stubs: a priced model, and the agent's own,
  # unpriced, model.
  def self.priced_registry : Nil
    ChatSpec.configure
    CrystalLLM.config.model_registry_store = ChatSpec::RegistryStore.new([
      CrystalLLM::Model.new(JSON.parse(%({"id": "priced-model", "name": "Priced Model", "provider": "fake",
        "pricing": {"text_tokens": {"standard": {"input_per_million": 1.0, "output_per_million": 2.0}}}})).as_h),
      CrystalLLM::Model.new(JSON.parse(%({"id": "unpriced-model", "name": "Unpriced Model", "provider": "fake"})).as_h),
    ])
    CrystalLLM::Models.reset!
  end
end

# Named as upstream's `stub_const` names them, for their prompt paths.
private class SpecImplicitPromptAgent < CrystalLLM::Agent
  model "gpt-5.4-nano"
end

private class SpecEnginePromptAgent < CrystalLLM::Agent
  model "gpt-5.4-nano"
end

private class SpecChatAgent < CrystalLLM::Agent
  model "scripted-1"
  instructions "Answer questions clearly."
end

private class SpecPricedAgent < CrystalLLM::Agent
  model "unpriced-model"
end

describe CrystalLLM::Agent do
  before_each { AgentSpec.configure }

  it "builds a configured plain chat via .chat with runtime inputs" do
    chat = AgentSpec::PlainChatAgent.chat(display_name: "Ava")

    chat.messages.first.role.should eq("system")
    chat.messages.first.content.should eq("Hello Ava")
    chat.tools.keys.should contain("echo_tool")
    chat.tool_prefs["choice"].should eq("required")
    chat.tool_prefs["calls"].should eq("one")
    chat.caching.should eq({"ttl" => JSON::Any.new("1h")})
    chat.provider_options.should eq(JSON.parse(%({"max_tokens": 12})).as_h)
  end

  it "applies max_output_tokens from the DSL macro" do
    AgentSpec::MaxOutputTokensAgent.chat.render["max_output_tokens"].should eq(1000)
  end

  it "applies tool_options separately from the declared tools" do
    AgentSpec::ToolOptionsAgent.tool_options.should eq({"choice" => "required", "calls" => "one", "concurrency" => "fibers"})

    chat = AgentSpec::ToolOptionsAgent.chat
    chat.tools.keys.should contain("echo_tool")
    chat.tool_prefs["choice"].should eq("required")
    chat.tool_prefs["calls"].should eq("one")
    chat.concurrency.should eq("fibers")
  end

  it "enables a provider tool once when agents that declare it share a chat" do
    chat = CrystalLLM.chat(model: "claude-haiku-4-5", provider: :anthropic)

    2.times { AgentSpec::Researcher.new(chat: chat) }
    AgentSpec::Editor.new(chat: chat)

    chat.provider_tools.should eq([JSON.parse(%({"name": "web_search", "options": {"max_uses": 2}})).as_h])
  end

  it "forwards the protocol model option to new chats" do
    calls = ChatSpec.script(ChatSpec.answer)

    AgentSpec::ProtocolAgent.chat.ask("Hello")

    calls.first.protocol.should eq("chat")
  end

  it "defers tool_options evaluation to a block" do
    AgentSpec::DeferredToolOptionsAgent.chat.tool_prefs["calls"].should eq("one")
  end

  it "returns the configured model keywords from the bare model reader" do
    AgentSpec::ModelReaderAgent.model.should eq({"model" => "gpt-5.4-nano", "provider" => "openai"})
  end

  it "exposes RubyLLM::Chat as chat in execution context for .chat" do
    AgentSpec::ChatClassNameAgent.chat.messages.first.content.should eq("CrystalLLM::Chat")
  end

  it "accepts the same thinking and caching option hashes as Chat" do
    AgentSpec::OptionHashesAgent.chat.thinking.should eq({"effort" => JSON::Any.new("high")})
    AgentSpec::OptionHashesAgent.chat.caching.should eq({"ttl" => JSON::Any.new("1h")})
  end

  it "lets agents enable provider-default prompt caching" do
    AgentSpec::DefaultCachingAgent.chat.caching.should eq({} of String => JSON::Any)
  end

  it "does not enable prompt caching unless configured" do
    AgentSpec::UncachedAgent.chat.caching.should be_nil
  end

  it "lets agent instances disable prompt caching" do
    agent = AgentSpec::DisabledCachingAgent.new

    agent.with_caching(false).should be(agent.chat)
    agent.caching.should be_false
  end

  it "exposes resolved thinking on agent instances" do
    AgentSpec::ThinkingAgent.new.thinking.should eq({"effort" => JSON::Any.new("low")})
  end

  it "starts without instructions when the default prompt is missing" do
    AgentSpec::UncachedAgent.chat.messages.should be_empty
  end

  it "raises when an explicitly referenced prompt is missing" do
    expect_raises(CrystalLLM::PromptNotFoundError, /Prompt file not found/) { AgentSpec::MissingPromptAgent.chat }
  end

  it "loads conventional instructions prompt automatically for named agents" do
    chat = SpecImplicitPromptAgent.chat

    chat.messages.first.role.should eq("system")
    chat.messages.first.content.should eq("Hello from CrystalLLM::Chat")
  end

  it "loads the conventional instructions prompt from a registered engine root" do
    chat = SpecEnginePromptAgent.chat

    chat.messages.first.role.should eq("system")
    chat.messages.first.content.should eq("Shipped by the engine")
  end

  it "supports inline schema DSL via schema do ... end" do
    schema = AgentSpec::SchemaDSLAgent.chat.schema.not_nil!

    schema["name"].should eq("Schema")
    schema["schema"]["type"].should eq("object")
    properties = schema["schema"]["properties"]
    properties["verdict"]["type"].should eq("string")
    properties["feedback"]["type"].should eq("string")
  end

  it "supports lambda schemas without DSL fallback" do
    strict_chat = AgentSpec::LambdaSchemaAgent.chat(strict: true)
    loose_chat = AgentSpec::LambdaSchemaAgent.chat(strict: false)

    strict_schema = strict_chat.schema.not_nil!
    strict_schema["name"].should eq("response")
    strict_schema["schema"]["type"].should eq("object")
    loose_chat.schema.should be_nil
  end

  it "can ask using the first configured chat model" do
    calls = ChatSpec.script(ChatSpec.answer("2 + 2 = 4"))

    response = SpecChatAgent.new.ask("What's 2 + 2?")

    response.content.not_nil!.should contain("4")
    response.role.should eq("assistant")
    calls.first.transcript.should eq([{"system", "Answer questions clearly."}, {"user", "What's 2 + 2?"}])
  end

  it "delegates add_message to the underlying chat interface" do
    agent = AgentSpec::UncachedAgent.new
    message = agent.add_message(role: :user, content: "Hello")

    message.role.should eq("user")
    message.content.should eq("Hello")
    agent.chat.messages.last.should eq(message)
  end

  it "exposes messages like RubyLLM::Chat" do
    agent = AgentSpec::UncachedAgent.new
    agent.add_message(role: :user, content: "First")

    agent.messages.should eq(agent.chat.messages)
    agent.messages.last.content.should eq("First")
  end

  it "keeps manual messages out of the usage ledger while they price themselves" do
    AgentSpec.priced_registry
    agent = SpecPricedAgent.new

    response = agent.add_message(role: :assistant, content: "Hi", input_tokens: 1_000, output_tokens: 2_000,
      model: "priced-model")

    response.tokens.to_h.should eq({"input_tokens" => JSON::Any.new(1_000_i64), "output_tokens" => JSON::Any.new(2_000_i64)})
    response.cost.total.should eq(0.005)
    agent.tokens.to_h.should be_empty
    agent.cost.total.should be_nil
  end

  it "uses the agent chat model for cost when the response model id cannot be resolved" do
    AgentSpec.priced_registry
    chat = CrystalLLM.chat(model: "priced-model")
    agent = AgentSpec::BareAgent.new(chat: chat)

    response = agent.add_message(role: :assistant, content: "Hi", input_tokens: 1_000, output_tokens: 2_000,
      model: "provider-backend-version")

    agent.model.cost_for(response).total.should eq(0.005)
    response.cost(model: agent.model).total.should eq(0.005)
  end

  it "delegates callback hooks to the underlying chat" do
    events = [] of String
    calls = ChatSpec.script(CrystalLLM::ServerError.new("primary failed"),
      ChatSpec.tool_call_message({"call_1", "progress_probe", {} of String => JSON::Any}), ChatSpec.answer)
    chat = ChatSpec.scripted_chat.with_tools(AgentSpec::ProgressProbe)
      .with_fallbacks(CrystalLLM::Models.find("scripted-2"))
    agent = AgentSpec::BareAgent.new(chat: chat)

    agent.before_request { events << "before_request" }.should be(chat)
    agent.before_message { events << "before_message" }.should be(chat)
    agent.after_message { events << "after_message" }.should be(chat)
    agent.before_tool_call { events << "before_tool_call" }.should be(chat)
    agent.after_tool_result { events << "after_tool_result" }.should be(chat)
    agent.after_tool_progress { events << "after_tool_progress" }.should be(chat)
    agent.before_fallback { events << "before_fallback" }.should be(chat)
    agent.after_fallback { events << "after_fallback" }.should be(chat)
    agent.ask("Use the tool")
    # The scripted provider stands in for the request it would have sent.
    calls.last.before_request.each(&.call(CrystalLLM::Protocol::Payload.new))

    events.uniq.sort.should eq(%w[
      before_request
      before_message
      after_message
      before_tool_call
      after_tool_result
      after_tool_progress
      before_fallback
      after_fallback
    ].sort)
  end

  it "delegates count_tokens and render to the underlying chat" do
    ChatSpec.with_server(FakeLLM.json({tokens: 42}), FakeLLM.json({tokens: 7})) do |requests|
      chat = CrystalLLM.chat(model: "fake-1")
      agent = AgentSpec::BareAgent.new(chat: chat)

      agent.count_tokens("Hello").should eq(42)
      agent.count_tokens.should eq(7)
      agent.render.should eq(chat.render)
      requests.first.body.should contain("Hello")
      requests.last.body.should_not contain("Hello")
    end
  end

  it "delegates cancellation to the underlying chat" do
    chat = CrystalLLM.chat(model: "gpt-5.4-nano")
    agent = AgentSpec::BareAgent.new(chat: chat)

    agent.cancel.should be(chat)
    agent.cancelled?.should be_true
  end

  it "applies class-configured fallbacks to new chats" do
    AgentSpec::FallbackAgent.fallbacks("gpt-4.1-mini",
      CrystalLLM::Models.find("claude-haiku-4-5", provider: :anthropic),
      on: CrystalLLM::RateLimitError)

    chat = AgentSpec::FallbackAgent.chat

    chat.fallbacks.map(&.id).should eq(%w[gpt-4.1-mini claude-haiku-4-5-20251001])
    chat.fallbacks.last.provider.should eq("anthropic")
    chat.fallback_errors.should eq([CrystalLLM::RateLimitError])
  end

  it "inherits fallback config to subclasses" do
    AgentSpec::FallbackChild.chat.fallbacks.map(&.id).should eq(["gpt-4.1-mini"])
    AgentSpec::FallbackChild.chat.fallback_errors.should eq([CrystalLLM::ServiceUnavailableError])
  end

  it "raises when fallback options are set without any fallback models" do
    agent_class = AgentSpec::FallbackOptionsAgent

    expect_raises(ArgumentError, /fallback model/) { agent_class.fallbacks(on: CrystalLLM::RateLimitError) }
  end

  it "supports Enumerable by delegating each to chat" do
    chat = CrystalLLM.chat(model: "gpt-5.4-nano")
    chat.add_message(role: :user, content: "first")
    chat.add_message(role: :user, content: "second")
    agent = AgentSpec::BareAgent.new(chat: chat)

    agent.map { |message| message.content.not_nil!.upcase }.should eq(%w[FIRST SECOND])
  end
end
