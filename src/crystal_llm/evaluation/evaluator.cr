# ported from lib/ruby_llm/evaluation/evaluator.rb @ ruby_llm 2.2.3
require "json"

module CrystalLLM
  class Evaluation
    # One declared criterion: its name, instructions, acceptance minimum,
    # and the evaluator that grades it when it is not the class's.
    #
    # Crystal-only: ruby_llm keeps a frozen Hash of the same fields.
    #
    # :nodoc:
    record Definition, name : String, instructions : String? = nil, minimum : Float64? = nil,
      evaluator : Evaluator? = nil do
      def with_instructions(instructions : String?) : Definition
        Definition.new(name, instructions, minimum, evaluator)
      end

      def to_h : Hash(String, JSON::Any)
        {"name" => JSON::Any.new(name), "instructions" => JSON::Any.new(instructions),
         "minimum" => JSON::Any.new(minimum)}
      end
    end

    # Grades a case's evidence: with a Judge or a decision model (native
    # judgments), or with a chat model or Agent class (the built-in
    # reviewer and its verdicts).
    #
    # Divergences from ruby_llm:
    # - The model keywords are typed: `model`, `provider`, `protocol`,
    #   `context`, and `assume_model_exists`; another keyword does not
    #   compile.
    # - A Judge or Agent class is used through a Proc built where its class
    #   is known, so a Judge with declared inputs does not compile as an
    #   evaluator (ruby_llm raises ArgumentError for the missing inputs).
    # - An Agent is built with the model settings this evaluator has; a
    #   `context:` is applied to its chat with `with_context`, as an Agent
    #   takes its own context from its `context` declaration (ruby_llm
    #   passes `context:` to the chat the Agent builds).
    #
    # :nodoc:
    class Evaluator
      # What an evaluator grades with.
      alias Target = String | Model | Judge.class | Agent.class | Nil

      # Judges the evidence with a Judge class: given the data, the
      # questions to add, the attachments, and this evaluator.
      alias JudgeRunner = Proc(JSON::Any, Hash(String, Hash(String, String)), Array(Evidence::Item), Evaluator, Judgment)

      # Builds the Agent that reviews one case, for this evaluator.
      alias AgentBuilder = Proc(Evaluator, Agent)

      getter target : Target
      getter model : String?
      getter provider : String?
      getter protocol : String?
      getter context : Context?
      getter assume_model_exists : Bool?

      @judge_runner : JudgeRunner? = nil
      @judge_class : Judge.class | Nil = nil
      @agent_builder : AgentBuilder? = nil

      # The settings an Agent class is built with.
      AGENT_SETTINGS = %w[model provider protocol assume_model_exists]

      # *target* is a model id, a Model, a Judge class, or nil (the default
      # chat model).
      def initialize(target : U = nil, *, model : String? = nil, provider : String | Symbol | Nil = nil,
                     protocol : String | Symbol | Nil = nil, context : Context? = nil,
                     assume_model_exists : Bool? = nil) forall U
        @model = model
        @provider = provider.try(&.to_s)
        @protocol = protocol.try(&.to_s)
        @context = context
        @assume_model_exists = assume_model_exists
        {% if U != U.instance && U.instance <= ::CrystalLLM::Judge %}
          @target = target
          @judge_class = target
          @judge_runner = JudgeRunner.new do |data, questions, attachments, evaluator|
            evaluator.judge_with(target, data, questions, attachments)
          end
          @agent_builder = AgentBuilder.new { |evaluator| evaluator.build_agent(Reviewer).as(Agent) }
        {% elsif U != U.instance && U.instance <= ::CrystalLLM::Agent %}
          @target = target
          @agent_builder = AgentBuilder.new { |evaluator| evaluator.build_agent(target).as(Agent) }
        {% else %}
          @agent_builder = AgentBuilder.new { |evaluator| evaluator.build_agent(Reviewer).as(Agent) }
          @target = Evaluator.plain_target(target)
        {% end %}
      end

      # :nodoc:
      def self.plain_target(target : String | Model | Nil) : Target
        target
      end

      # :nodoc:
      def self.plain_target(target) : Target
        raise ArgumentError.new("An evaluator must be a model, Agent class, or Judge class")
      end

      # The names of the questions a Judge class declares.
      def question_names : Array(String)
        @judge_class.try(&.question_definitions.keys) || [] of String
      end

      # The evaluator's identity, as a report records it.
      def description : Hash(String, JSON::Any)
        target = self.target
        data = {"class" => JSON::Any.new(target.is_a?(Judge.class) || target.is_a?(Agent.class) ? target.name : nil)}
        settings = self.settings
        %w[model provider protocol].each do |key|
          settings[key]?.try { |value| data[key] = JSON::Any.new(value) }
        end
        data["questions"] = JSON::Any.new(@judge_class.try do |klass|
          klass.question_definitions.transform_values do |question|
            instructions = question.instructions
            JSON::Any.new({"type"         => JSON::Any.new(question.type),
                           "instructions" => instructions.is_a?(JSON::Any) ? instructions : JSON::Any.new(nil)})
          end
        end)
        data
      end

      # Grades *data* against *definitions*, one Result each.
      def call(data : Hash(String, JSON::Any), definitions : Array(Definition), *,
               attachments : Array(Evidence::Item)) : Array(Evaluation::Result)
        if @judge_class || decision_model?
          judge(data, definitions, attachments)
        else
          review(data, definitions, attachments)
        end
      end

      # The model settings, with a model target's id and provider.
      #
      # :nodoc:
      def settings : Hash(String, String)
        settings = {} of String => String
        model.try { |value| settings["model"] = value }
        provider.try { |value| settings["provider"] = value }
        protocol.try { |value| settings["protocol"] = value }
        case target = self.target
        when Model
          settings["model"] = target.id
          settings["provider"] = target.provider
        when String
          settings["model"] = target
        end
        settings
      end

      private def decision_model? : Bool
        target = self.target
        return false if target.is_a?(Judge.class) || target.is_a?(Agent.class) || protocol
        return target.type == "judgment" if target.is_a?(Model)

        settings = self.settings
        config = context.try(&.config) || CrystalLLM.config
        model, _ = Models.resolve(settings["model"]? || config.default_model, provider: settings["provider"]?,
          assume_model_exists: assume_model_exists || false, config: config)
        model.try(&.type) == "judgment"
      end

      private def judge(data : Hash(String, JSON::Any), definitions : Array(Definition),
                        attachments : Array(Evidence::Item)) : Array(Evaluation::Result)
        names = question_names
        questions = {} of String => Hash(String, String)
        definitions.each do |definition|
          next if names.includes?(definition.name)

          instructions = definition.instructions || raise KeyError.new("key not found: :instructions")
          questions[definition.name] = {"type" => "probability", "instructions" => instructions}
        end
        input = JSON::Any.new(data)
        response = if runner = @judge_runner
                     runner.call(input, questions, attachments, self)
                   else
                     judge_with(Judge, input, questions, attachments)
                   end
        evidence = Evidence.new(response).data
        definitions.map do |definition|
          Evaluation::Result.new(name: definition.name, value: response.fetch(definition.name),
            minimum: definition.minimum, model: response.model, evidence: evidence)
        end
      end

      # Judges with *klass*, passing only the settings this evaluator has
      # (ruby_llm: `**settings`), so a Judge's declared model stays unless
      # the evaluator names another.
      #
      # :nodoc:
      def judge_with(klass : T.class, input : JSON::Any, questions : Hash(String, Hash(String, String)),
                     attachments : Array(Evidence::Item)) : Judgment forall T
        settings = self.settings
        raise ArgumentError.new("unknown keyword: :protocol") if settings.has_key?("protocol")

        model = settings["model"]?
        provider = settings["provider"]?
        assume = assume_model_exists
        {% begin %}
          {% for combination in [[true, true, true], [true, true, false], [true, false, true], [true, false, false],
                                 [false, true, true], [false, true, false], [false, false, true], [false, false, false]] %}
            {% names = %w[model provider assume] %}
            {% keywords = %w[model provider assume_model_exists] %}
            {% conditions = [0, 1, 2].map { |index| combination[index] ? "!#{names[index].id}.nil?" : "#{names[index].id}.nil?" } %}
            {% arguments = [0, 1, 2].select { |index| combination[index] }.map { |index| "#{keywords[index].id}: #{names[index].id}.not_nil!" } %}
            if {{ conditions.join(" && ").id }}
              return klass.judge(input, questions: questions, with: attachments, context: context{% for argument in arguments %}, {{ argument.id }}{% end %})
            end
          {% end %}
        {% end %}
        raise "unreachable"
      end

      private def review(data : Hash(String, JSON::Any), definitions : Array(Definition),
                         attachments : Array(Evidence::Item)) : Array(Evaluation::Result)
        unless definitions.all?(&.minimum.nil?)
          raise ArgumentError.new("Minimum applies to decision probabilities and scores, not LLM verdicts")
        end

        agent = review_agent(definitions)
        response = agent.ask(data.to_json, with: attachments)
        raise Error.new("Evaluator stopped before completing its assessment") unless agent.complete?

        Evaluator.parse_results(response.parsed, definitions, model: agent.messages.last.model,
          evidence: Evidence.new(agent).data)
      end

      private def review_agent(definitions : Array(Definition)) : Agent
        builder = @agent_builder || raise ArgumentError.new("This evaluator does not review with an Agent")
        agent = builder.call(self)
        unless agent.schema.nil?
          raise ArgumentError.new("An evaluation Agent must leave its schema to the evaluation runner")
        end

        criteria = definitions.to_h do |definition|
          {definition.name, definition.instructions || raise KeyError.new("key not found: :instructions")}
        end
        agent.with_instructions("Assess these criteria independently:\n#{criteria.to_json}", append: true)
        agent.with_schema(Evaluator.response_schema(definitions))
        agent
      end

      # Builds a fresh *klass* with only the settings this evaluator has
      # (ruby_llm: `agent_class.new(**settings)`), so an Agent's declared
      # model stays unless the evaluator names another.
      #
      # :nodoc:
      def build_agent(klass : T.class) : T forall T
        settings = self.settings
        model = settings["model"]?
        provider = settings["provider"]?
        protocol = settings["protocol"]?
        assume = assume_model_exists
        agent = nil
        {% begin %}
          {% names = %w[model provider protocol assume] %}
          {% for model in [true, false] %}
            {% for provider in [true, false] %}
              {% for protocol in [true, false] %}
                {% for assume in [true, false] %}
                  {% present = [model, provider, protocol, assume] %}
                  {% conditions = [0, 1, 2, 3].map { |bit| present[bit] ? "!#{names[bit].id}.nil?" : "#{names[bit].id}.nil?" } %}
                  {% arguments = [0, 1, 2, 3].select { |bit| present[bit] }.map { |bit| "#{AGENT_SETTINGS[bit].id}: #{names[bit].id}.not_nil!" } %}
                  if {{ conditions.join(" && ").id }}
                    agent = klass.new({{ arguments.join(", ").id }})
                  end
                {% end %}
              {% end %}
            {% end %}
          {% end %}
        {% end %}
        agent = agent.not_nil!
        context.try { |value| agent.with_context(value) }
        agent
      end

      # Reads the reviewer's verdicts: one `{verdict, reason}` per criterion.
      #
      # :nodoc:
      def self.parse_results(values : JSON::Any?, definitions : Array(Definition), *, model : String?,
                             evidence : JSON::Any) : Array(Evaluation::Result)
        names = definitions.map(&.name)
        fields = values.try(&.as_h?)
        unless fields && fields.keys.sort == names.sort
          raise Error.new("Evaluator returned missing or unexpected criterion names")
        end

        verdicts = {"pass" => true, "fail" => false, "unknown" => nil}
        definitions.map do |definition|
          verdict = fields[definition.name].as_h? || raise KeyError.new("key not found: \"verdict\"")
          label = verdict["verdict"]? || raise KeyError.new("key not found: \"verdict\"")
          unless (text = label.as_s?) && verdicts.has_key?(text)
            raise KeyError.new("key not found: #{label.to_json}")
          end
          reason = verdict["reason"]? || raise KeyError.new("key not found: \"reason\"")
          Evaluation::Result.new(name: definition.name, value: verdicts[text], reason: reason.as_s? || reason.to_json,
            model: model, evidence: evidence)
        end
      end

      # The structured output a reviewer answers with.
      #
      # :nodoc:
      def self.response_schema(definitions : Array(Definition)) : Hash(String, JSON::Any)
        item = JSON.parse({
          type: "object",
          properties: {verdict: {type: "string", enum: %w[pass fail unknown]}, reason: {type: "string"}},
          required: %w[verdict reason], additionalProperties: false,
        }.to_json)
        {
          "type"                 => JSON::Any.new("object"),
          "properties"           => JSON::Any.new(definitions.to_h { |definition| {definition.name, item} }),
          "required"             => JSON::Any.new(definitions.map { |definition| JSON::Any.new(definition.name) }),
          "additionalProperties" => JSON::Any.new(false),
        }
      end
    end
  end
end
