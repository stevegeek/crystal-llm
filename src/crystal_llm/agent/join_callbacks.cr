# ported from lib/ruby_llm/agent/join_callbacks.rb @ ruby_llm 2.3.0
module CrystalLLM
  class Agent
    # Registers the block as a `Chat#around_join` callback on every chat
    # the agent builds or finds. Subclasses inherit the callbacks declared
    # when they are defined. Returns the list of callbacks.
    #
    #     class SupportAgent < CrystalLLM::Agent
    #       around_join do |queued, join|
    #         join.call(sender: queued.sender)
    #       end
    #     end
    #
    # The block runs as `Chat#around_join` runs it, not on the agent, as
    # in ruby_llm.
    def self.around_join(&block : QueuedMessage, Chat::Join ->) : Array(Proc(QueuedMessage, Chat::Join, Nil))
      callbacks = declarations.around_join_callbacks
      callbacks << ->(queued : QueuedMessage, join : Chat::Join) { block.call(queued, join); nil }
      callbacks
    end

    # :nodoc:
    def self.around_join_callbacks : Array(Proc(QueuedMessage, Chat::Join, Nil))
      declarations.around_join_callbacks
    end

    private def apply_join_callbacks(chat : Chat) : Nil
      # The declared Proc itself, so a chat configured again does not
      # register it twice.
      self.class.declarations.around_join_callbacks.each { |callback| chat.around_join(&callback) }
    end
  end
end
