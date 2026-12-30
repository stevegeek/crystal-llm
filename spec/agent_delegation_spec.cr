# ported from spec/ruby_llm/agent_delegation_spec.rb @ ruby_llm 2.3.0.
# Chats run on the scripted provider's models; the deprecation warnings are
# read from the log rather than from a stubbed deprecator, and owners are
# objects that include `Accounting::Usage::Owner`. "delegates around_join to
# the underlying chat" checks the chat's own return value where ruby_llm
# stubs it. "classifies every method defined on Chat" reads the method table
# while compiling, leaving out what other specs add to Chat. Not ported: the
# closing `parent.around_join` without a block of "applies around_join
# callbacks declared on the class, inherited by subclasses" (a compile error
# here).

require "./spec_helper"
require "./support/chat_helpers"

module AgentDelegationSpec
  class Person
    include CrystalLLM::Accounting::Usage::Owner
    getter name : String

    def initialize(@name : String)
    end
  end

  ALICE = Person.new("alice")
  BOB   = Person.new("bob")

  class Plain < CrystalLLM::Agent
  end

  class_getter events = [] of String

  class JoinParent < CrystalLLM::Agent
    around_join do |queued, join|
      AgentDelegationSpec.events << "parent #{queued.content}"
      join.call
    end
  end

  class JoinChild < JoinParent
    around_join do |_queued, join|
      AgentDelegationSpec.events << "child"
      join.call
    end
  end

  def self.chat : CrystalLLM::Chat
    ChatSpec.script
    ChatSpec.scripted_chat
  end
end

describe CrystalLLM::Agent do
  it "delegates Chat state and cache boundaries to the underlying chat" do
    chat = AgentDelegationSpec.chat
      .with_provider_tools(:web_search)
      .with_tool_options(concurrency: :fibers)
      .with_end_user("customer-42")
      .with_owner(AgentDelegationSpec::ALICE)
      .with_fallbacks("scripted-2")
    chat.add_message(role: :user, content: "Hello")
    agent = AgentDelegationSpec::Plain.new(chat: chat)

    agent.provider.should be(chat.provider)
    agent.provider_tools.should eq(chat.provider_tools)
    agent.concurrency.should eq("fibers")
    agent.end_user.should eq("customer-42")
    agent.owner.should be(AgentDelegationSpec::ALICE)
    agent.with_owner(AgentDelegationSpec::BOB).should be(chat)
    agent.fallbacks.should eq(chat.fallbacks)
    log = capture_log { agent.cache_until_here.should be(chat) }
    agent.waiting?.should be_false
    log.should match(/CrystalLLM::Chat#cache_until_here is deprecated and will be removed in CrystalLLM 3\.0\. Use .*Message#cache_until_here/)
  end

  it "delegates deprecated enumeration to the chat, which warns" do
    chat = AgentDelegationSpec.chat
    chat.add_message(role: :user, content: "Hello")
    agent = AgentDelegationSpec::Plain.new(chat: chat)

    log = capture_log do
      agent.map(&.content).should eq(["Hello"])
      agent.messages.map(&.content).should eq(["Hello"])
    end
    warning = "Enumerable on CrystalLLM::Chat is deprecated and will be removed in CrystalLLM 3.0. " \
              "Use CrystalLLM::Chat#messages instead."
    log.scan(warning).size.should eq(1)
  end

  it "delegates model_id to the underlying chat" do
    chat = AgentDelegationSpec.chat

    chat.model_id.should eq(chat.model.id)
    AgentDelegationSpec::Plain.new(chat: chat).model_id.should eq(chat.model.id)
  end

  it "delegates around_join to the underlying chat" do
    chat = AgentDelegationSpec.chat
    agent = AgentDelegationSpec::Plain.new(chat: chat)

    agent.around_join { nil }.should be(chat)
  end

  it "delegates withdraw to the underlying chat" do
    chat = AgentDelegationSpec.chat
    queued = chat.queue("Hello")

    AgentDelegationSpec::Plain.new(chat: chat).withdraw(queued).should be_true
    chat.queued_messages.should be_empty
  end

  it "delegates join_queued_messages to the underlying chat" do
    chat = AgentDelegationSpec.chat
    chat.queue("Hello")

    AgentDelegationSpec::Plain.new(chat: chat).join_queued_messages.map(&.content).should eq(["Hello"])
  end

  it "applies around_join callbacks declared on the class, inherited by subclasses" do
    AgentDelegationSpec.events.clear
    chat = AgentDelegationSpec.chat
    agent = AgentDelegationSpec::JoinChild.new(chat: chat)
    AgentDelegationSpec::JoinChild.new(chat: chat)
    chat.queue("Hello")

    agent.join_queued_messages

    AgentDelegationSpec.events.should eq(["parent Hello", "child"])
    AgentDelegationSpec::JoinParent.around_join_callbacks.size.should eq(1)
  end

  it "classifies every method defined on Chat" do
    # What ruby_llm leaves out, by its names, then what only Crystal has.
    expected = %w[
      approval_pending? denied_tool_call_ids close_unfinished_tool_calls compacting? continue_turn fallback_errors
      message_queue= messages= prepare_message raise_if_pending_tool_calls!
      raise_if_prompt_attachments! run= run_around_join take_queued_messages tool_call_state= tool_prefs
      add_usage_entry usage_entries usage_entries= scoped_callbacks
    ] + %w[ask_as clone dup inspect_attributes placeholder?]

    {% begin %}
      {% delegated = [] of Nil %}
      {% for type in [CrystalLLM::Agent] + CrystalLLM::Agent.ancestors.select(&.name.starts_with?("CrystalLLM")) %}
        {% for method in type.methods %}
          {% delegated << method.name.stringify if method.visibility == :public %}
        {% end %}
      {% end %}
      {% missing = CrystalLLM::Chat.methods.select do |method|
           method.visibility == :public && method.filename.includes?("/src/crystal_llm/") &&
             !delegated.includes?(method.name.stringify)
         end %}
      {{ missing.map(&.name.stringify).uniq }}.sort.should eq(expected.sort)
    {% end %}
  end
end
