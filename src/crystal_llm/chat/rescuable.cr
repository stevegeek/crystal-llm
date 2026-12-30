# ported from lib/ruby_llm/chat/rescuable.rb @ ruby_llm 2.3.0
module CrystalLLM
  class Chat
    # Runs a chat's operations through the `rescue_from` handlers of the
    # agent that configured it, however the chat was reached. Only the
    # outermost operation rescues: `ask` runs `complete`, and a handler's
    # value must not stand in for a step of a loop that is still running.
    #
    # Divergences from ruby_llm:
    #
    # - ruby_llm prepends this module, which wraps each of `OPERATIONS` with
    #   `define_method`. Here Chat's operations run inside `rescued { ... }`.
    # - In Ruby the handler's value becomes the operation's value, whatever
    #   it is. A Crystal operation has one return type, so the handler's
    #   value stands in only when it has that type: a Message for `ask`,
    #   `say`, `complete`, `generate`, `step`, and `compact`, and nil for
    #   `complete` and `step`. `ask_later` and `run_tools` return the chat
    #   once a handler dealt with the error. Where the value cannot stand in
    #   (`count_tokens`, or no Message for an operation that returns one) the
    #   exception is raised again.
    #
    # Chat's operations are marked `@[Raises]`. They recurse through tools,
    # sub-agents, and handlers back into the chat, and Crystal 1.21 compiles
    # a method that raises only through a call still being compiled as one
    # that cannot raise, depending on compile order. A `begin` around a call
    # to it then has no landing pad, so neither `rescue` nor `ensure` runs.
    #
    # :nodoc:
    module Rescuable
      OPERATIONS = %w[ask say ask_later complete generate run_tools step count_tokens compact]

      # Whatever handles the errors of a chat's operations: an Agent with
      # `rescue_from` handlers. `rescue_with_handler` returns the handler's
      # value, or raises again when no handler matches.
      module Rescuer
        abstract def rescue_with_handler(exception : Exception) : Message?
      end

      @rescuer : Rescuer? = nil
      @rescuing = false
      @agent_callback_receivers : Hash(String, Rescuer)? = nil
      @agent_callbacks = [] of AgentCallback

      # An agent's callback registered on a chat: the hook it is under, the
      # agent class, the declaration, and which closure of the hook it is.
      record AgentCallback, hook : String, key : String, callback : Agent::Callback, closure : Void*

      def rescuer=(@rescuer : Rescuer?)
      end

      # The agent whose `rescue_from` handlers run on the chat's operations,
      # or nil. A persistence layer runs a record's operations through them
      # with `rescuing_with`. Crystal-only: ruby_llm has the writer alone.
      #
      # :nodoc:
      def rescuer : Rescuer?
        @rescuer
      end

      # The agents whose callback macros run on this chat, by agent class
      # name.
      def agent_callback_receivers : Hash(String, Rescuer)
        @agent_callback_receivers ||= {} of String => Rescuer
      end

      # Registers *callback* for the agent class named *key*. A copy of the
      # chat builds these blocks again, so another agent that takes it over
      # gets its own callbacks.
      def agent_callback(key : String, callback : Agent::Callback) : Nil
        callback.register(self, agent_callback_receivers, key)
        @callbacks.closures(callback.hook).last?.try do |closure|
          @agent_callbacks << AgentCallback.new(callback.hook, key, callback, closure)
        end
      end

      # Runs the block, handing an exception it raises to *agent*. Returns
      # the block's value, or the handler's when it has the same type.
      def rescuing_with(agent : Rescuer, & : -> T) : T forall T
        return yield if @rescuing

        begin
          @rescuing = true
          yield
        rescue error : Exception
          @rescuing = false
          value = agent.rescue_with_handler(error)
          value.is_a?(T) ? value : raise error
        ensure
          @rescuing = false
        end
      end

      private def rescued(& : -> T) : T forall T
        rescuer = @rescuer
        return yield unless rescuer

        rescuing_with(rescuer) { yield }
      end

      # As `rescued`, for an operation that returns the chat.
      private def rescued_chat(& : ->) : Nil
        rescuer = @rescuer
        return yield unless rescuer
        return yield if @rescuing

        begin
          @rescuing = true
          yield
        rescue error : Exception
          @rescuing = false
          rescuer.rescue_with_handler(error)
          nil
        ensure
          @rescuing = false
        end
      end

      private def copy_rescuable_state : Nil
        @rescuing = false
        @agent_callback_receivers = agent_callback_receivers.dup
        rebind_agent_callbacks
      end

      private def rebind_agent_callbacks : Nil
        source = @agent_callbacks
        @agent_callbacks = [] of AgentCallback
        source.each do |entry|
          index = @callbacks.closures(entry.hook).index(entry.closure)
          next unless index

          agent_callback(entry.key, entry.callback)
          @callbacks.move_last(entry.hook, index)
        end
      end
    end
  end
end
