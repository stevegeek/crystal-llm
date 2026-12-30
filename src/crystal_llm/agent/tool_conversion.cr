# ported from lib/ruby_llm/agent/tool_conversion.rb @ ruby_llm 2.3.0
module CrystalLLM
  class Agent
    # Returns what the agent does, which a model reads when the agent is
    # one of its tools (see `to_tool`).
    def self.description : String?
      declarations.description
    end

    # Sets what the agent does.
    #
    #     class ResearchAgent < CrystalLLM::Agent
    #       description "Researches a question across the web and reports back"
    #     end
    def self.description(text : String) : String
      declarations.description = text
    end

    # Returns an AgentTool that runs this agent as a subagent: a model hands
    # it a task and gets its answer back. Keywords matching inputs are given
    # to every run; the agent's other inputs become parameters the model
    # fills. `Chat#with_tools` and `Agent.tools` take an Agent class too,
    # and convert it with no inputs.
    #
    #     chat.with_tools(ResearchAgent.to_tool(workspace: current_workspace))
    #     chat.with_tools(ResearchAgent)
    def self.to_tool(**inputs) : AgentTool
      AgentTool.for(self, inputs)
    end
  end
end
