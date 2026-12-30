# ported from lib/ruby_llm/chat/agent_run.rb @ ruby_llm 2.3.0
module CrystalLLM
  class Chat
    # Wraps a run of a chat an Agent configured in one `agent.crystal_llm`
    # event, whether it is reached through the chat, the agent, or a
    # persisted record. Only the outermost operation of a run opens one, so
    # `ask`, `complete`, and the moves they make report a single event.
    #
    # Divergence: ruby_llm prepends this module, which wraps each of
    # `OPERATIONS` with `define_method`. Crystal has neither, so Chat's own
    # `complete`, `generate`, `run_tools`, and `step` run inside
    # `agent_run { ... }`.
    #
    # :nodoc:
    module AgentRun
      OPERATIONS = %w[complete generate run_tools step]

      # What an `agent.crystal_llm` event names: the Agent class that
      # configured the chat. An Agent class `extend`s it.
      module AgentClass
        abstract def name : String
        abstract def description : String?
      end

      # The chats whose agent run is open in the current fiber. Fibers a run
      # starts carry it across with `Support::FiberStorage`, and it is
      # emptied when the run ends, so their later turns open events of their
      # own.
      RUNNING = Support::FiberLocal(Array(Chat)).new

      # The Agent class that configured the chat, which its instrumentation
      # events name.
      property agent_class : AgentClass? = nil

      # Runs the block inside one `agent.crystal_llm` event when an Agent
      # configured the chat, unless a run of this chat is already open.
      def running_agent(&block : -> T) : T forall T
        agent_class = @agent_class
        previous = RUNNING.get
        return block.call if agent_class.nil? || previous.try(&.first?).try(&.same?(self))

        run = [self.as(Chat)]
        RUNNING.set(run)
        begin
          payload = Support::Instrumentation::Payload.new
          payload["agent_name"] = agent_class.name
          payload["chat"] = self.as(Chat)
          agent_class.description.try { |description| payload["agent_description"] = description }
          @run.chat_id.try { |chat_id| payload["chat_id"] = chat_id }
          CrystalLLM.instrument("agent.crystal_llm", payload, config: @config) { |_event| block.call }
        ensure
          run.clear
          RUNNING.set(previous)
        end
      end

      private def agent_run(&block : -> T) : T forall T
        running_agent(&block)
      end

      private def agent_fields(payload : Support::Instrumentation::Payload) : Support::Instrumentation::Payload
        @agent_class.try { |agent_class| payload["agent_name"] = agent_class.name }
        payload
      end
    end
  end
end
