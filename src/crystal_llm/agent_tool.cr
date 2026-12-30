# ported from lib/ruby_llm/agent_tool.rb @ ruby_llm 2.3.0
module CrystalLLM
  # The Tool an Agent class becomes when it goes wherever tools go, so a
  # model can hand work to it: a subagent. `Agent.to_tool` returns one, and
  # `Chat#with_tools` and `Agent.tools` convert an Agent class themselves.
  #
  #     class ResearchAgent < CrystalLLM::Agent
  #       description "Researches a question across the web and reports back"
  #       tools WebSearch, ReadPage
  #     end
  #
  #     chat.with_tools(ResearchAgent).ask "What changed in Crystal 1.21?"
  #
  # The tool is named after the agent (`research_agent`, or
  # `billing_research_agent` for `Billing::ResearchAgent`) and takes a
  # `task`, everything the agent needs written to stand alone, plus the
  # agent's inputs that `to_tool` was not given. Each call runs a fresh
  # instance of the agent on the task, under the owner of the chat that
  # called it, and returns the content of its last answer, or the value of
  # the `Agent.rescue_from` handler that ran.
  #
  # The agent lives only as long as its call, so it has to finish within
  # it. When it stops to wait instead, for an approval, a question, or a
  # task, the call raises ConfigurationError. To let a subagent wait for a
  # person, give it a chat of its own, as the Agents guide shows.
  #
  # Divergences from ruby_llm, which builds a Tool class for each agent and
  # set of given inputs (`AgentTool.for`): one AgentTool instance holds
  # what that class would, so `agent_class`, `input_parameters`, the name,
  # and the parameters are the instance's. An input the model gives is
  # converted to the type its agent declares; a value of another type is
  # an "Invalid tool arguments" result, as for any tool.
  class AgentTool < Tool
    GUIDE = "https://rubyllm.com/agents/#subagents-that-wait-for-a-person"

    # The Agent class this tool runs.
    getter agent_class : Agent.class

    # The agent's inputs that the model supplies, as parameters.
    #
    # :nodoc:
    getter input_parameters : Array(String)

    @tool_name : String
    @tool_description : String
    @run : Proc(Hash(String, JSON::Any), Agent)

    # Returns the tool for *agent_class*, with the inputs in *given* left
    # out of its parameters and given to every run.
    #
    # :nodoc:
    def self.for(agent_class : A.class, given : T) : AgentTool forall A, T
      inputs = agent_class.input_names
      if inputs.includes?("task")
        raise ArgumentError.new("#{agent_class.name} has an input named task, which its tool takes for the prompt")
      end

      given_names = {% if T.keys.empty? %}[] of String{% else %}[{{ T.keys.map(&.stringify).splat }}]{% end %}
      missing = inputs - given_names
      run = ->(model_inputs : Hash(String, JSON::Any)) do
        {% if T.keys.empty? %}
          agent_class.new(__agent_json_inputs: model_inputs).as(Agent)
        {% else %}
          agent_class.new(**given, __agent_json_inputs: model_inputs).as(Agent)
        {% end %}
      end
      new(agent_class, missing, run)
    end

    # :nodoc:
    def initialize(@agent_class : Agent.class, @input_parameters : Array(String), @run : Proc(Hash(String, JSON::Any), Agent))
      @tool_name = Support::Utils.underscore(@agent_class.name.gsub("::", "_"))
      @tool_description = @agent_class.description || "Hands a task to the #{@agent_class.name} agent, which reports back."
    end

    # Returns the agent's name in snake case, such as `research_agent`.
    def name : String
      @tool_name
    end

    def description : String?
      @tool_description
    end

    def parameters_schema : Hash(String, JSON::Any)?
      schemas = @agent_class.input_schemas
      parameters = {} of String => Parameter
      parameters["task"] = Parameter.new("task",
        description: "Everything the agent needs to do the work, written to stand alone")
      @input_parameters.each do |input|
        schema = schemas[input]?
        parameters[input] = Parameter.new(input, type: schema.try(&.["type"]?).try(&.as_s?),
          description: "The agent's #{input}", schema: schema)
      end
      SchemaDefinition.from_parameters(parameters).try(&.json_schema)
    end

    # Runs a fresh instance of the agent on *task*, with the inputs given to
    # `Agent.to_tool` and those the model chose, and returns the content of
    # its last answer. Raises ConfigurationError, naming what the agent
    # waits for, when it stops to wait instead of answering.
    def execute(task : String, inputs : Tool::Rest)
      chosen = inputs.to_h.select { |name, _| @input_parameters.includes?(name) }
      missing = @input_parameters.reject { |name| chosen.has_key?(name) }
      unless missing.empty?
        return {"error" => "Invalid tool arguments: missing keyword#{"s" if missing.size > 1}: #{missing.join(", ")}"}
      end

      agent = begin
        @run.call(chosen)
      rescue error : Tool::Signature::InvalidArgument
        return {"error" => "Invalid tool arguments: #{error.message}"}
      end
      owner = Accounting::Usage.owner
      agent.with_owner(owner) unless owner.nil?
      answer = begin
        agent.ask(task)
      rescue error : Exception
        return agent.handled_value(error) || raise error
      end
      raise ConfigurationError.new(stopped(agent)) if agent.waiting?

      answer.content
    end

    private def stopped(agent : Agent) : String
      people = agent.pending_questions.map do |question|
        "a person to #{question.approval? ? "approve" : "answer"} #{question.tool_call.try(&.name)}"
      end
      tasks = agent.pending_tasks.map { |task| "the task of #{task.tool_call.try(&.name)}" }
      "#{@agent_class.name} stopped to wait for #{(people + tasks).join(" and ")}, but an agent used " \
      "as a tool has to finish within its call. To let it wait, give it a chat of its own: #{GUIDE}"
    end
  end
end
