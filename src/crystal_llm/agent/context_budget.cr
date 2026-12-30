# ported from lib/ruby_llm/agent/context_budget.rb @ ruby_llm 2.3.0
module CrystalLLM
  class Agent
    # Keeps tool results within shares of the model's context window in
    # chats this agent builds, applied via `Chat#with_context_budget`, in
    # place of `Configuration#context_budget`. Pass nil for no budget.
    #
    #     context_budget per_result: 0.25, per_request: 0.7
    #     context_budget window: 128_000, per_request: 0.7
    #     context_budget nil
    #
    # A block is evaluated for each chat, with the agent's inputs and
    # `chat` in scope, and returns the options, or nil for no budget.
    #
    #     context_budget { {window: model_window, per_request: 0.7} if model_window }
    macro context_budget(budget = :__agent_unset, **shares, &block)
      {% if block %}
        {% unless shares.empty? && budget == :__agent_unset %}
          {% raise "context_budget takes options or a block, not both" %}
        {% end %}
        {% ::CrystalLLM::Agent::BLOCKS << nil %}{% number = ::CrystalLLM::Agent::BLOCKS.size %}
        __block_method({{ number }}, nil) {{ block }}
        {{ @type }}.__declare_context_budget(::CrystalLLM::Agent::Deferred(::CrystalLLM::Chat::ContextBudget::Budget?).new { |%agent| ::CrystalLLM::Chat::ContextBudget.normalize(%agent.as({{ @type }}).__agent_block_{{ number }}) })
      {% elsif budget == :__agent_unset %}
        {{ @type }}.__declare_context_budget(::CrystalLLM::Chat::ContextBudget.normalize({{ shares.double_splat }}) || false)
      {% else %}
        {{ @type }}.__declare_context_budget(::CrystalLLM::Chat::ContextBudget.normalize({{ budget }}, {{ shares.double_splat }}) || false)
      {% end %}
    end

    # Sets the context budget of chats this agent builds, from values only.
    def self.context_budget(budget : Hash | NamedTuple | Nil = NamedTuple.new, **shares) : Nil
      __declare_context_budget(Chat::ContextBudget.normalize(budget, **shares) || false)
    end

    # :nodoc:
    def self.__declare_context_budget(value : Chat::ContextBudget::Budget | Bool | Deferred(Chat::ContextBudget::Budget?)) : Nil
      declarations.context_budget = value
      nil
    end

    private def apply_context_budget(chat : Chat) : Nil
      case budget = self.class.declarations.context_budget
      when Nil      then nil
      when Bool     then chat.with_context_budget(nil)
      when Deferred then chat.with_context_budget(budget.call(self))
      else               chat.with_context_budget(budget)
      end
    end
  end
end
