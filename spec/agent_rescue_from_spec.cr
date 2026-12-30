# ported from spec/ruby_llm/agent_rescue_from_spec.rb @ ruby_llm 2.3.0.
# ruby_llm stubs the operation (or `provider.complete`) to raise; here the
# scripted provider raises the error, and each operation that does not call
# the provider fails as it would: `run_tools` through a tool that raises,
# `ask_later` and `compact` with tool calls still unanswered
# (PendingToolCallsError), and `count_tokens` through a fake server that
# answers 429; `complete` and `step` get a user message to answer first.
# Handlers are declared when a class is defined, so each example has its
# own agent class, and a parent class reopened after its subclass stands
# in for `parent.rescue_from` called later. A handler's
# value stands in for an operation's only when it is a Message (see
# `Chat::Rescuable`), so the handlers answer with a Message whose content
# says what ruby_llm's return value did; `ask_later` and `run_tools` return
# the chat once a handler dealt with the error, and `count_tokens` raises
# the error again after its handler ran. Crystal has no StandardError, so
# "matches StandardErrors with a handler for one of their ancestors"
# handles Exception, by class and by name. "preserves the original
# backtrace when re-raising" checks the backtrace the error got when first
# raised, since Crystal cannot set one. Not ported: "rejects classes that
# can never match a StandardError when they are declared" and the
# "argument checking" examples (compile errors here), "runs handlers on an
# object that only quacks like a chat" (an agent wraps a Chat), and the
# closing `not_to have_received(:rescuing_with)` of "leaves a chat alone
# when neither the agent nor its parents declare handlers" (a stub on the
# chat).

require "./spec_helper"
require "./support/chat_helpers"

module AgentRescueFromSpec
  def self.reply(content : String) : CrystalLLM::Message
    CrystalLLM::Message.new(role: :assistant, content: content)
  end

  def self.rate_limit : CrystalLLM::RateLimitError
    CrystalLLM::RateLimitError.new("slow down")
  end

  class Boom < CrystalLLM::Tool
    description "Fails"

    def name : String
      "boom"
    end

    def execute
      raise AgentRescueFromSpec.rate_limit
    end
  end

  # Leaves *chat* with a tool call to `boom` that has no result yet.
  def self.pending_call(chat : CrystalLLM::Chat) : Nil
    chat.with_tools(Boom)
    chat.add_message(ChatSpec.tool_call_message({"call_1", "boom", {} of String => JSON::Any}))
  end

  class Base < CrystalLLM::Agent
    model "scripted-1"
  end

  # handler dispatch

  class Named < Base
    class_getter handled = [] of Exception
    rescue_from CrystalLLM::RateLimitError, with: :handle

    private def handle(error)
      Named.handled << error
      AgentRescueFromSpec.reply("rescued")
    end
  end

  class ZeroArity < Base
    rescue_from CrystalLLM::RateLimitError, with: :handle

    private def handle
      AgentRescueFromSpec.reply("no_args")
    end
  end

  class BlockHandler < Base
    rescue_from(CrystalLLM::RateLimitError) { |error| AgentRescueFromSpec.reply("#{self.class} #{chat.class} #{error.message}") }
  end

  class Listed < Base
    rescue_from CrystalLLM::RateLimitError, CrystalLLM::ServerError, with: :handle

    private def handle(error)
      AgentRescueFromSpec.reply(error.class.name)
    end
  end

  class BaseClass < Base
    rescue_from CrystalLLM::Error, with: :handle

    private def handle(_error)
      AgentRescueFromSpec.reply("base_class")
    end
  end

  class LastMatching < Base
    rescue_from CrystalLLM::Error, with: :handle_generic
    rescue_from CrystalLLM::RateLimitError, with: :handle_specific

    private def handle_generic(_error)
      AgentRescueFromSpec.reply("generic")
    end

    private def handle_specific(_error)
      AgentRescueFromSpec.reply("specific")
    end
  end

  class ByName < Base
    rescue_from "CrystalLLM::RateLimitError", with: :handle

    private def handle(_error)
      AgentRescueFromSpec.reply("by_name")
    end
  end

  module Transient
  end

  class TransientError < CrystalLLM::Error
    include Transient
  end

  class ByModule < Base
    rescue_from AgentRescueFromSpec::Transient, with: :handle

    private def handle(_error)
      AgentRescueFromSpec.reply("rescued")
    end
  end

  class ByException < Base
    rescue_from Exception, with: :handle

    private def handle(_error)
      AgentRescueFromSpec.reply("rescued")
    end
  end

  class ByExceptionName < Base
    rescue_from "Exception", with: :handle

    private def handle(_error)
      AgentRescueFromSpec.reply("rescued")
    end
  end

  class Undefined < Base
    rescue_from "Namespace::NeverLoadedError", with: :handle

    private def handle(_error)
      AgentRescueFromSpec.reply("unreachable")
    end
  end

  class Guarded < Base
    class_getter handled = [] of String
    rescue_from CrystalLLM::RateLimitError, CrystalLLM::PendingToolCallsError, with: :handle

    private def handle(error)
      Guarded.handled << error.class.name
      AgentRescueFromSpec.reply("rescued")
    end
  end

  class GuardedAddMessage < Base
    rescue_from CrystalLLM::InvalidRoleError, with: :handle

    private def handle(_error)
      AgentRescueFromSpec.reply("rescued")
    end
  end

  # re-raising

  class Unmatched < Base
    rescue_from CrystalLLM::RateLimitError, with: :handle

    private def handle(_error)
      AgentRescueFromSpec.reply("rescued")
    end
  end

  class ReRaising < Base
    class_getter instrumented = [] of Exception
    rescue_from CrystalLLM::RateLimitError, with: :handle

    private def handle(error)
      ReRaising.instrumented << error
      raise error
    end
  end

  # inheritance

  class HandlingParent < Base
    rescue_from CrystalLLM::RateLimitError, with: :handle

    private def handle(_error)
      AgentRescueFromSpec.reply("from_parent")
    end
  end

  class InheritingChild < HandlingParent
  end

  class BareParent < Base
  end

  class HandlingChild < BareParent
    rescue_from CrystalLLM::RateLimitError, with: :handle

    private def handle(_error)
      AgentRescueFromSpec.reply("from_child")
    end
  end

  class LateParent < Base
  end

  class LateChild < LateParent
  end

  class LateParent
    rescue_from(CrystalLLM::RateLimitError) { AgentRescueFromSpec.reply("added_later") }
  end

  class OverrideParent < Base
    rescue_from CrystalLLM::Error, with: :handle

    private def handle(_error)
      AgentRescueFromSpec.reply("from_parent")
    end
  end

  class OverrideChild < OverrideParent
    rescue_from CrystalLLM::Error, with: :handle_in_child

    private def handle_in_child(_error)
      AgentRescueFromSpec.reply("from_child")
    end
  end

  # chats the class methods build

  # An agent with an `account` input whose handler for *error_class*
  # answers "rescued <error class>". The block's declarations follow it.
  macro handling(name, error_class = CrystalLLM::RateLimitError, &block)
    class {{ name }} < CrystalLLM::Agent
      model "scripted-1"
      inputs :account
      rescue_from {{ error_class }}, with: :handle
      {{ block.body if block }}

      private def handle(error)
        AgentRescueFromSpec.reply("rescued #{error.class}")
      end
    end
  end

  handling Handling
  handling ServerHandling, CrystalLLM::ServerError

  handling GuardedChat, CrystalLLM::RateLimitError do
    class_getter handled = [] of String
    rescue_from CrystalLLM::PendingToolCallsError do |error|
      GuardedChat.handled << error.class.name
      AgentRescueFromSpec.reply("rescued #{error.class}")
    end
  end

  class LateChatParent < Base
  end

  class LateChatChild < LateChatParent
  end

  class LateChatParent
    rescue_from(CrystalLLM::RateLimitError) { AgentRescueFromSpec.reply("added_later") }
  end

  class NoHandlerChild < BareParent
  end

  handling ReRaisingOnce do
    class_getter handled = [] of Exception
    rescue_from(CrystalLLM::RateLimitError) do |error|
      ReRaisingOnce.handled << error
      raise error
    end
  end

  handling Retrying do
    class_property attempts = 0
    rescue_from(CrystalLLM::RateLimitError) do |error|
      Retrying.attempts += 1
      Retrying.attempts == 1 ? chat.complete : AgentRescueFromSpec.reply(error.class.name)
    end
  end

  handling ChatInputs do
    class_property seen_chat : CrystalLLM::Chat? = nil
    rescue_from(CrystalLLM::RateLimitError) do
      ChatInputs.seen_chat = chat
      AgentRescueFromSpec.reply("#{account} #{self.class}")
    end
  end

  handling InstanceInputs do
    class_property seen_agent : CrystalLLM::Agent? = nil
    rescue_from(CrystalLLM::RateLimitError) do
      InstanceInputs.seen_agent = self
      AgentRescueFromSpec.reply(account.as_s)
    end
  end

  class TemperatureInput < Base
    inputs :temperature
  end
end

describe CrystalLLM::Agent do
  describe "handler dispatch" do
    it "calls the named handler with the exception" do
      rate_limit = AgentRescueFromSpec.rate_limit
      ChatSpec.script(rate_limit)
      agent = AgentRescueFromSpec::Named.new

      agent.ask("hi").content.should eq("rescued")
      AgentRescueFromSpec::Named.handled.size.should eq(1)
      AgentRescueFromSpec::Named.handled.first.should be(rate_limit)
    end

    it "calls a zero-arity handler without arguments" do
      ChatSpec.script(AgentRescueFromSpec.rate_limit)
      agent = AgentRescueFromSpec::ZeroArity.new

      agent.ask("hi").content.should eq("no_args")
    end

    it "runs a block handler in the agent instance" do
      ChatSpec.script(AgentRescueFromSpec.rate_limit)
      agent = AgentRescueFromSpec::BlockHandler.new

      agent.ask("hi").content.should eq("#{agent.class} CrystalLLM::Chat slow down")
    end

    it "registers one handler for each listed exception class" do
      ChatSpec.script(CrystalLLM::ServerError.new("boom"))
      agent = AgentRescueFromSpec::Listed.new

      agent.ask("hi").content.should eq("CrystalLLM::ServerError")
    end

    it "matches subclasses of the declared exception class" do
      ChatSpec.script(AgentRescueFromSpec.rate_limit)
      agent = AgentRescueFromSpec::BaseClass.new

      agent.ask("hi").content.should eq("base_class")
    end

    it "uses the last matching handler" do
      ChatSpec.script(AgentRescueFromSpec.rate_limit)
      agent = AgentRescueFromSpec::LastMatching.new

      agent.ask("hi").content.should eq("specific")
    end

    it "resolves exception classes named as strings" do
      ChatSpec.script(AgentRescueFromSpec.rate_limit)
      agent = AgentRescueFromSpec::ByName.new

      agent.ask("hi").content.should eq("by_name")
    end

    it "matches errors that include a module handled by rescue_from" do
      ChatSpec.script(AgentRescueFromSpec::TransientError.new("slow down"))
      agent = AgentRescueFromSpec::ByModule.new

      agent.ask("hi").content.should eq("rescued")
    end

    it "matches StandardErrors with a handler for one of their ancestors, by class or by name" do
      ChatSpec.script(AgentRescueFromSpec.rate_limit, AgentRescueFromSpec.rate_limit)

      AgentRescueFromSpec::ByException.new.ask("hi").content.should eq("rescued")
      AgentRescueFromSpec::ByExceptionName.new.ask("hi").content.should eq("rescued")
    end

    it "ignores handlers whose exception class is not defined" do
      ChatSpec.script(AgentRescueFromSpec.rate_limit)
      agent = AgentRescueFromSpec::Undefined.new

      expect_raises(CrystalLLM::RateLimitError) { agent.ask("hi") }
    end

    it "guards every chat operation that talks to the provider" do
      %w[ask say ask_later complete generate run_tools step count_tokens].each do |operation|
        AgentRescueFromSpec::Guarded.handled.clear
        case operation
        when "ask_later"
          ChatSpec.script
          agent = AgentRescueFromSpec::Guarded.new
          AgentRescueFromSpec.pending_call(agent.chat)
          agent.ask_later.should be(agent.chat)
          AgentRescueFromSpec::Guarded.handled.should eq(["CrystalLLM::PendingToolCallsError"])
        when "run_tools"
          ChatSpec.script
          agent = AgentRescueFromSpec::Guarded.new
          AgentRescueFromSpec.pending_call(agent.chat)
          agent.run_tools.should be(agent.chat)
          AgentRescueFromSpec::Guarded.handled.should eq(["CrystalLLM::RateLimitError"])
        when "count_tokens"
          ChatSpec.with_server(FakeLLM.error(429, "slow down")) do
            agent = AgentRescueFromSpec::Guarded.new(model: "fake-1")
            expect_raises(CrystalLLM::RateLimitError) { agent.count_tokens }
            AgentRescueFromSpec::Guarded.handled.should eq(["CrystalLLM::RateLimitError"])
          end
        else
          ChatSpec.script(AgentRescueFromSpec.rate_limit)
          agent = AgentRescueFromSpec::Guarded.new
          # complete and step have nothing to answer in an empty chat.
          agent.add_message(role: :user, content: "hi") if operation.in?("complete", "step")
          result = case operation
                   when "ask"      then agent.ask
                   when "say"      then agent.say
                   when "complete" then agent.complete
                   when "generate" then agent.generate
                   else                 agent.step
                   end
          result.try(&.content).should eq("rescued")
          AgentRescueFromSpec::Guarded.handled.should eq(["CrystalLLM::RateLimitError"])
        end
      end
    end

    it "leaves unguarded delegated methods alone" do
      ChatSpec.script
      agent = AgentRescueFromSpec::GuardedAddMessage.new

      expect_raises(CrystalLLM::InvalidRoleError) { agent.add_message(role: :bogus, content: "hi") }
    end
  end

  describe "re-raising" do
    it "re-raises exceptions no handler matches" do
      ChatSpec.script(CrystalLLM::ServerError.new("boom"))
      agent = AgentRescueFromSpec::Unmatched.new

      expect_raises(CrystalLLM::ServerError, "boom") { agent.ask("hi") }
    end

    it "re-raises when the agent declares no handlers" do
      ChatSpec.script(AgentRescueFromSpec.rate_limit)
      agent = AgentRescueFromSpec::Base.new

      expect_raises(CrystalLLM::RateLimitError, "slow down") { agent.ask("hi") }
    end

    it "preserves the original backtrace when re-raising" do
      error = AgentRescueFromSpec.rate_limit
      begin
        raise error
      rescue
      end
      backtrace = error.backtrace?
      ChatSpec.script(error)
      agent = AgentRescueFromSpec::Base.new

      raised = expect_raises(CrystalLLM::RateLimitError) { agent.ask("hi") }
      raised.backtrace?.should eq(backtrace)
    end

    it "propagates an exception the handler re-raises" do
      rate_limit = AgentRescueFromSpec.rate_limit
      ChatSpec.script(rate_limit)
      agent = AgentRescueFromSpec::ReRaising.new

      expect_raises(CrystalLLM::RateLimitError, "slow down") { agent.ask("hi") }
      AgentRescueFromSpec::ReRaising.instrumented.size.should eq(1)
      AgentRescueFromSpec::ReRaising.instrumented.first.should be(rate_limit)
    end
  end

  describe "inheritance" do
    it "inherits handlers declared on the parent" do
      ChatSpec.script(AgentRescueFromSpec.rate_limit)
      agent = AgentRescueFromSpec::InheritingChild.new

      agent.ask("hi").content.should eq("from_parent")
    end

    it "keeps subclass handlers out of the parent" do
      ChatSpec.script(AgentRescueFromSpec.rate_limit, AgentRescueFromSpec.rate_limit)
      child_agent = AgentRescueFromSpec::HandlingChild.new
      parent_agent = AgentRescueFromSpec::BareParent.new

      child_agent.ask("hi").content.should eq("from_child")
      expect_raises(CrystalLLM::RateLimitError) { parent_agent.ask("hi") }
    end

    it "inherits handlers the parent declares after the subclass is defined" do
      ChatSpec.script(AgentRescueFromSpec.rate_limit)
      agent = AgentRescueFromSpec::LateChild.new

      agent.ask("hi").content.should eq("added_later")
    end

    it "lets a subclass override an inherited handler" do
      ChatSpec.script(AgentRescueFromSpec.rate_limit)
      agent = AgentRescueFromSpec::OverrideChild.new

      agent.ask("hi").content.should eq("from_child")
    end
  end

  describe "chats the class methods build" do
    it "runs handlers on a chat from ::chat" do
      ChatSpec.script(AgentRescueFromSpec.rate_limit)
      chat = AgentRescueFromSpec::Handling.chat

      chat.ask("hi").content.should eq("rescued CrystalLLM::RateLimitError")
    end

    it "guards every operation of a chat from ::chat" do
      %w[ask say ask_later complete generate run_tools step count_tokens compact].each do |operation|
        AgentRescueFromSpec::GuardedChat.handled.clear
        case operation
        when "ask_later"
          ChatSpec.script
          chat = AgentRescueFromSpec::GuardedChat.chat
          AgentRescueFromSpec.pending_call(chat)
          chat.ask_later.should be(chat)
          AgentRescueFromSpec::GuardedChat.handled.should eq(["CrystalLLM::PendingToolCallsError"])
        when "compact"
          ChatSpec.script
          chat = AgentRescueFromSpec::GuardedChat.chat
          AgentRescueFromSpec.pending_call(chat)
          chat.compact.not_nil!.content.should eq("rescued CrystalLLM::PendingToolCallsError")
        when "run_tools"
          ChatSpec.script
          chat = AgentRescueFromSpec::GuardedChat.chat
          AgentRescueFromSpec.pending_call(chat)
          chat.run_tools.should be(chat)
        when "count_tokens"
          ChatSpec.with_server(FakeLLM.error(429, "slow down")) do
            chat = AgentRescueFromSpec::GuardedChat.chat(model: "fake-1")
            expect_raises(CrystalLLM::RateLimitError) { chat.count_tokens }
          end
        else
          ChatSpec.script(AgentRescueFromSpec.rate_limit)
          chat = AgentRescueFromSpec::GuardedChat.chat
          chat.add_message(role: :user, content: "hi") if operation.in?("complete", "step")
          result = case operation
                   when "ask"      then chat.ask
                   when "say"      then chat.say
                   when "complete" then chat.complete
                   when "generate" then chat.generate
                   else                 chat.step
                   end
          result.try(&.content).should eq("rescued CrystalLLM::RateLimitError")
        end
      end
    end

    it "runs handlers a parent declares after the subclass is defined on a chat from ::chat" do
      ChatSpec.script(AgentRescueFromSpec.rate_limit)

      AgentRescueFromSpec::LateChatChild.chat.ask("hi").content.should eq("added_later")
    end

    it "leaves a chat alone when the agent declares no handlers" do
      ChatSpec.script(AgentRescueFromSpec.rate_limit)
      chat = AgentRescueFromSpec::Base.chat

      expect_raises(CrystalLLM::RateLimitError) { chat.ask("hi") }
    end

    it "leaves a chat alone when neither the agent nor its parents declare handlers" do
      ChatSpec.script(AgentRescueFromSpec.rate_limit)
      chat = AgentRescueFromSpec::NoHandlerChild.chat

      expect_raises(CrystalLLM::RateLimitError) { chat.ask("hi") }
    end

    it "re-raises errors no handler matches on a chat from ::chat" do
      ChatSpec.script(AgentRescueFromSpec.rate_limit)
      chat = AgentRescueFromSpec::ServerHandling.chat

      expect_raises(CrystalLLM::RateLimitError) { chat.ask("hi") }
    end

    it "runs handlers on a call chained from a delegated setter" do
      ChatSpec.script(AgentRescueFromSpec.rate_limit)
      agent = AgentRescueFromSpec::Handling.new

      agent.with_temperature(0.1).ask("hi").content.should eq("rescued CrystalLLM::RateLimitError")
    end

    it "runs a re-raising handler once, at the outermost operation" do
      first = AgentRescueFromSpec.rate_limit
      second = AgentRescueFromSpec.rate_limit
      ChatSpec.script(first, second)
      agent = AgentRescueFromSpec::ReRaisingOnce.new

      expect_raises(CrystalLLM::RateLimitError) { agent.ask("hi") }
      expect_raises(CrystalLLM::RateLimitError) { agent.chat.ask("hi") }
      handled = AgentRescueFromSpec::ReRaisingOnce.handled
      handled.size.should eq(2)
      handled[0].should be(first)
      handled[1].should be(second)
    end

    it "rescues again on the next operation" do
      ChatSpec.script(AgentRescueFromSpec.rate_limit, AgentRescueFromSpec.rate_limit)
      chat = AgentRescueFromSpec::Handling.chat

      chat.ask("first")

      chat.complete.try(&.content).should eq("rescued CrystalLLM::RateLimitError")
    end

    it "guards an operation a handler retries" do
      ChatSpec.script(AgentRescueFromSpec.rate_limit, AgentRescueFromSpec.rate_limit)
      chat = AgentRescueFromSpec::Retrying.chat

      chat.ask("hi").content.should eq("CrystalLLM::RateLimitError")
      AgentRescueFromSpec::Retrying.attempts.should eq(2)
    end

    it "gives handlers on a chat from ::chat its inputs and the chat" do
      ChatSpec.script(AgentRescueFromSpec.rate_limit)
      built = AgentRescueFromSpec::ChatInputs.chat(account: "acme")

      built.ask("hi").content.should eq("acme AgentRescueFromSpec::ChatInputs")
      AgentRescueFromSpec::ChatInputs.seen_chat.should be(built)
    end

    it "gives handlers on an instance the inputs passed to ::new" do
      ChatSpec.script(AgentRescueFromSpec.rate_limit)
      agent = AgentRescueFromSpec::InstanceInputs.new(account: "acme")

      agent.chat.ask("hi").content.should eq("acme")
      AgentRescueFromSpec::InstanceInputs.seen_agent.should be(agent)
    end

    it "keeps delegated readers when an input shares their name" do
      ChatSpec.script

      AgentRescueFromSpec::TemperatureInput.new(temperature: 2).temperature.should be_nil
    end

    it "stops rescuing a chat rewrapped by an agent without handlers" do
      ChatSpec.script(AgentRescueFromSpec.rate_limit)
      chat = AgentRescueFromSpec::Handling.chat
      AgentRescueFromSpec::Base.new(chat: chat)

      expect_raises(CrystalLLM::RateLimitError) { chat.ask("hi") }
    end

    it "runs handlers on a copy of the chat" do
      ChatSpec.script(AgentRescueFromSpec.rate_limit)
      chat = AgentRescueFromSpec::Handling.chat

      chat.dup.ask("hi").content.should eq("rescued CrystalLLM::RateLimitError")
    end

    it "keeps the transcript of a copy apart from the original" do
      ChatSpec.script(AgentRescueFromSpec.rate_limit)
      chat = AgentRescueFromSpec::Handling.chat

      chat.dup.ask("hi")

      chat.messages.should be_empty
    end

    it "runs handlers on a copy made during an operation" do
      ChatSpec.script
      chat = AgentRescueFromSpec::Handling.chat
      copy = nil.as(CrystalLLM::Chat?)
      raising = Proc(ChatSpec::Call, CrystalLLM::Message).new do
        copy ||= chat.dup
        raise AgentRescueFromSpec.rate_limit
      end
      ChatSpec::Scripted.replies = [raising, raising] of ChatSpec::Reply

      chat.ask("hi")

      copy.not_nil!.complete.try(&.content).should eq("rescued CrystalLLM::RateLimitError")
    end
  end
end
