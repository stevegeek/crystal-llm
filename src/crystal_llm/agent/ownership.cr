# ported from lib/ruby_llm/agent/ownership.rb @ ruby_llm 2.3.0
module CrystalLLM
  class Agent
    # Sets whoever the usage of chats this agent builds or finds is
    # attributed to, applied via `Chat#with_owner`. A block defers
    # evaluation until the chat is built, so the owner can come from the
    # agent's inputs or, for a persisted chat, from `chat`. Subclasses
    # inherit it. Called with no arguments, returns the configured value.
    #
    #     owner { account }
    #     owner house_account
    #
    # The owner is set once the chat has its context, and before the
    # instructions and tools that may read it.
    macro owner(value = nil, &block)
      {% if value.is_a?(NilLiteral) && !block %}
        {{ @type }}.declared_owner
      {% elsif block || value.is_a?(ProcLiteral) %}
        {% ::CrystalLLM::Agent::BLOCKS << nil %}{% number = ::CrystalLLM::Agent::BLOCKS.size %}
        __block_method({{ number }}, {{ value }}) {{ block }}
        {{ @type }}.__declare_owner(::CrystalLLM::Agent::Deferred(::CrystalLLM::Accounting::Usage::Owner?).new { |%agent| %agent.as({{ @type }}).__agent_block_{{ number }}.as(::CrystalLLM::Accounting::Usage::Owner?) })
      {% else %}
        {{ @type }}.__declare_owner({{ value }})
      {% end %}
    end

    # Sets the owner of chats this agent builds, from a value only.
    def self.owner(value : Accounting::Usage::Owner? = nil) : Accounting::Usage::Owner | Deferred(Accounting::Usage::Owner?) | Nil
      value.nil? ? declared_owner : __declare_owner(value)
    end

    # :nodoc:
    def self.declared_owner : Accounting::Usage::Owner | Deferred(Accounting::Usage::Owner?) | Nil
      declarations.owner
    end

    # :nodoc:
    def self.__declare_owner(value : Accounting::Usage::Owner | Deferred(Accounting::Usage::Owner?)) : Accounting::Usage::Owner | Deferred(Accounting::Usage::Owner?) | Nil
      declarations.owner = value
    end

    # Returns whoever the usage of the agent's chat is attributed to, as
    # `Chat#owner` describes.
    def owner : Accounting::Usage::Owner?
      chat.owner
    end

    private def apply_owner(chat : Chat) : Nil
      owner = self.class.declarations.owner
      chat.with_owner(evaluate(owner)) unless owner.nil?
    end
  end
end
