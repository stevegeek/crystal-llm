# ported from lib/ruby_llm/judge.rb @ ruby_llm 2.2.3
require "json"
require "./judge/data"
require "./judge/builder"
require "./judge/question"

module CrystalLLM
  # Defines reusable probability, choice, and score questions over
  # application data.
  #
  #     class TicketTriage < CrystalLLM::Judge
  #       probability :urgent, "Does this need attention today?"
  #       choice :department, "Which team should handle this?" do
  #         billing "Payments and refunds"
  #         technical "Bugs and integrations"
  #       end
  #     end
  #
  #     TicketTriage.judge("Please refund my duplicate charge today.").urgent.probability
  #
  # Uses `Configuration#default_judgment_model` unless a model is declared
  # or supplied for the call. An isolated context supplies its own default.
  #
  # Blocks and Procs resolve once per judgment, with declared inputs
  # available as methods. Hashes and Arrays preserve structured instructions
  # and criteria.
  #
  # Divergences from ruby_llm:
  # - `model`, `provider_options`, `inputs`, `probability`, `choice`, and
  #   `score` are macros, so that their blocks (and `-> { }` literals given
  #   as values) run when a judgment resolves them, with the judge's inputs
  #   in reach. Called on a class held in a variable they are methods, which
  #   take values only.
  # - Inputs are declared with their types (`inputs teams : Array(Team)`);
  #   a bare name (`inputs :ticket`) is a `JSON::Any` input, converted from
  #   any JSON-compatible value. A missing or unknown input, and an input
  #   named like an existing method, do not compile (ruby_llm raises
  #   ArgumentError). A subclass that declares inputs replaces its parent's.
  # - `model` takes `provider:` and `assume_model_exists:` besides the model,
  #   and a call takes `model:`, `provider:`, `assume_model_exists:`, and
  #   `provider_options:`; another option does not compile.
  # - Each judge class has its own `Judgment` subclass (`TicketTriage::Judgment`,
  #   a subclass of its parent judge's), which its judgments are. A question
  #   its class body declares gets a typed reader there (`urgent` returns a
  #   `Probability`), since a `CrystalLLM::Judgment` answer is a union. A
  #   question declared through the method forms, passed as `questions:`, or
  #   named like an existing `Judgment` method or not as a method name, has
  #   no typed reader; `#[]`, `#fetch`, and the untyped readers read it.
  class Judge
    # What a judge class declares. A subclass starts from a copy of its
    # parent's.
    #
    # :nodoc:
    class Declarations
      property model_options = {} of String => Data::Value
      property input_names = [] of String
      property question_definitions = {} of String => Question
      property provider_options : Data::Value = JSON::Any.new({} of String => JSON::Any)
      property declared_names = [] of String

      def inherit : Declarations
        copy = Declarations.new
        copy.model_options = model_options.dup
        copy.input_names = input_names.dup
        copy.question_definitions = question_definitions.dup
        copy.provider_options = provider_options
        copy
      end
    end

    # The options `model` accepts besides the model.
    #
    # :nodoc:
    MODEL_OPTIONS = %w[provider assume_model_exists]

    # :nodoc:
    RESOLVING = Support::FiberLocal(Judge).new

    # The judge whose judgment is resolving its blocks and Procs.
    #
    # :nodoc:
    def self.resolving : Judge
      RESOLVING.get || raise ArgumentError.new("Judge inputs are read while a judgment resolves")
    end

    @@declarations : Declarations? = nil

    # :nodoc:
    def self.declarations : Declarations
      @@declarations ||= Declarations.new
    end

    # The judgments of a judge class: a `CrystalLLM::Judgment` with a typed
    # reader per question the class declares. Each judge class defines its
    # own, a subclass of its parent judge's.
    class Judgment < ::CrystalLLM::Judgment
    end

    # The `Judgment` subclass of this judge class.
    #
    # :nodoc:
    def self.judgment_class
      Judgment
    end

    macro inherited
      # The judgments of `{{ @type }}`, with a typed reader per question it
      # declares.
      class Judgment < {{ @type.superclass }}::Judgment
      end

      # :nodoc:
      def self.judgment_class
        Judgment
      end

      @@declarations : ::CrystalLLM::Judge::Declarations? = nil

      # :nodoc:
      def self.declarations : ::CrystalLLM::Judge::Declarations
        @@declarations ||= {{ @type.superclass }}.declarations.inherit
      end

      # Copies the parent's declarations now, as ruby_llm's `inherited` does.
      declarations
    end

    # Turns a block or a `-> { }` literal into a value a judgment resolves,
    # with the judge of class *type* as the block's scope.
    #
    # :nodoc:
    macro deferred(type, value = nil, &block)
      {% if block %}
        ::CrystalLLM::Judge::Data::Deferred.new do |%scope|
          ::CrystalLLM::Judge::Builder.build(%scope.as({{ type }})) do {% unless block.args.empty? %}|{{ block.args.splat }}|{% end %}
            {{ block.body }}
          end
        end
      {% elsif value.is_a?(ProcLiteral) %}
        ::CrystalLLM::Judge::Data::Deferred.new do |%scope|
          ::CrystalLLM::Judge::Builder.build(%scope.as({{ type }})) do
            {{ value.body }}
          end
        end
      {% else %}
        {{ value }}
      {% end %}
    end

    # Sets the model and provider used by this judge. A block or a `-> { }`
    # literal resolves the model using runtime inputs. With no arguments,
    # returns the settings. Without a declaration, uses
    # `Configuration#default_judgment_model`.
    #
    #     model "clef-flash", provider: :ollama
    #     model { tier == "pro" ? "jev-1" : "jev-flash" }
    macro model(value = nil, **options, &block)
      {% if value.is_a?(NilLiteral) && options.empty? && !block %}
        {{ @type }}.model_options
      {% elsif block && !value.is_a?(NilLiteral) %}
        {% raise "Pass a model or a block, not both" %}
      {% elsif block %}
        {{ @type }}.declare_model(::CrystalLLM::Judge.deferred({{ @type }}) {{ block }}{% unless options.empty? %}, {{ options.double_splat }}{% end %})
      {% else %}
        {{ @type }}.declare_model(::CrystalLLM::Judge.deferred({{ @type }}, {{ value }}){% unless options.empty? %}, {{ options.double_splat }}{% end %})
      {% end %}
    end

    # Returns the model settings this judge declares.
    def self.model : Hash(String, Data::Value)
      model_options
    end

    # Sets the model and provider used by this judge, from values only.
    def self.model(value, **options) : Hash(String, Data::Value)
      declare_model(value, **options)
    end

    # :nodoc:
    def self.model_options : Hash(String, Data::Value)
      declarations.model_options
    end

    # :nodoc:
    def self.declare_model(value, **options : **T) : Hash(String, Data::Value) forall T
      {% for key in T.keys %}
        {% unless MODEL_OPTIONS.includes?(key.stringify) %}
          {% raise "Unknown model option: #{key}" %}
        {% end %}
      {% end %}
      settings = {} of String => Data::Value
      options.each { |key, option| settings[key.to_s] = Data.copy(option) }
      settings["model"] = Data.copy(value)
      declarations.model_options = settings
    end

    # Declares required runtime inputs available in question and data
    # blocks. With no arguments, returns the declared names.
    #
    #     inputs teams : Array(Team)
    #     choice :department, "Which team?", -> { teams.to_h { |team| {team.slug, team.description} } }
    macro inputs(*names)
      {% if names.empty? %}
        {{ @type }}.input_names
      {% else %}
        {% declarations = names.map { |name| name.is_a?(TypeDeclaration) ? {name.var.id, name.type, true} : {name.id, "::JSON::Any".id, false} } %}
        {% for declaration in declarations %}
          {% if ([@type] + @type.ancestors).any? { |type| type.has_method?(declaration[0]) } %}
            {% raise "Judge input conflicts with a method: #{declaration[0]}" %}
          {% end %}
          @{{ declaration[0] }} : {{ declaration[1] }}?

          # Returns the runtime input `{{ declaration[0] }}`.
          def {{ declaration[0] }} : {{ declaration[1] }}
            @{{ declaration[0] }}.as({{ declaration[1] }})
          end

          # Returns the runtime input `{{ declaration[0] }}` of the judge
          # whose judgment is resolving, for the Procs a declaration holds.
          def self.{{ declaration[0] }} : {{ declaration[1] }}
            ::CrystalLLM::Judge.resolving.as({{ @type }}).{{ declaration[0] }}
          end
        {% end %}

        # Creates a judge with the runtime inputs its class declares.
        def initialize(*, {% for declaration in declarations %}{{ declaration[0] }}{% if declaration[2] %} : {{ declaration[1] }}{% end %}, {% end %})
          {% for declaration in declarations %}
            {% if declaration[2] %}
              @{{ declaration[0] }} = {{ declaration[0] }}
            {% else %}
              @{{ declaration[0] }} = ::CrystalLLM::Support::JSONValue.any({{ declaration[0] }})
            {% end %}
          {% end %}
        end

        # Judges *input* with the runtime inputs this judge declares.
        def self.judge(input = nil, *, {% for declaration in declarations %}{{ declaration[0] }}{% if declaration[2] %} : {{ declaration[1] }}{% end %}, {% end %} **options) : ::CrystalLLM::Judgment
          new({% for declaration in declarations %}{{ declaration[0] }}: {{ declaration[0] }}, {% end %}).judge(input, **options)
        end

        # :ditto:
        def self.judge(input = nil, *, {% for declaration in declarations %}{{ declaration[0] }}{% if declaration[2] %} : {{ declaration[1] }}{% end %}, {% end %} **options, &) : ::CrystalLLM::Judgment
          new({% for declaration in declarations %}{{ declaration[0] }}: {{ declaration[0] }}, {% end %}).judge(input, **options) { |%data| with %data yield %data }
        end

        {{ @type }}.declare_inputs([{{ declarations.map { |declaration| declaration[0].stringify }.splat }}])
      {% end %}
    end

    # Returns the names of the runtime inputs this judge declares.
    def self.input_names : Array(String)
      declarations.input_names
    end

    # :nodoc:
    def self.declare_inputs(names : Array(String)) : Nil
      declarations.input_names = names
    end

    # Sets provider-specific request options as a Hash (or named
    # arguments), a `-> { }` literal, or a block. With no arguments, returns
    # the declared options.
    macro provider_options(value = nil, **options, &block)
      {% unless options.empty? %}
        {% raise "Pass provider options as a Hash or as named arguments, not both" unless value.is_a?(NilLiteral) %}
        {% value = "{#{options.double_splat}}".id %}
      {% end %}
      {% if block && !value.is_a?(Nop) && !value.is_a?(NilLiteral) %}
        {% raise "Pass provider options or a block, not both" %}
      {% elsif block %}
        {{ @type }}.declare_provider_options(::CrystalLLM::Judge.deferred({{ @type }}) {{ block }})
      {% elsif value.is_a?(Nop) || value.is_a?(NilLiteral) %}
        {{ @type }}.declared_provider_options
      {% else %}
        {{ @type }}.declare_provider_options(::CrystalLLM::Judge.deferred({{ @type }}, {{ value }}))
      {% end %}
    end

    # Returns the provider options this judge declares.
    def self.provider_options : Data::Value
      declared_provider_options
    end

    # Sets provider-specific request options, from a value only.
    def self.provider_options(value) : Data::Value
      declare_provider_options(value)
    end

    # :nodoc:
    def self.declared_provider_options : Data::Value
      declarations.provider_options
    end

    # :nodoc:
    def self.declare_provider_options(value) : Data::Value
      declarations.provider_options = Data.copy(value)
    end

    # Declares a yes/no question whose answer is the probability of yes.
    # Optional criteria describe `yes` and `no` in a Hash, a `-> { }`
    # literal, or a block.
    #
    #     probability :urgent, "Does this need attention today?" do
    #       yes "An explicit deadline today"
    #       no "No deadline or a later deadline"
    #     end
    macro probability(name, instructions = nil, criteria = nil, &block)
      ::CrystalLLM::Judge.declare_question_macro({{ @type }}, {{ name }}, "probability", {{ instructions }}, {{ criteria }}) {{ block }}
    end

    # Declares a question selecting one named option. Options are a Hash, a
    # `-> { }` literal returning a Hash, or a block declaring named
    # descriptions.
    #
    #     choice :department, "Which team?" do
    #       billing "Payments and refunds"
    #       other nil
    #     end
    macro choice(name, instructions = nil, options = nil, &block)
      ::CrystalLLM::Judge.declare_question_macro({{ @type }}, {{ name }}, "choice", {{ instructions }}, {{ options }}) {{ block }}
    end

    # Declares a question scored against ordered levels. Levels are an
    # Array, or a `-> { }` literal or block returning one. Scores can fall
    # between level indexes.
    #
    #     score :frustration, "How frustrated is the customer?", ["Calm", "Frustrated", "Angry"]
    macro score(name, instructions = nil, levels = nil, &block)
      ::CrystalLLM::Judge.declare_question_macro({{ @type }}, {{ name }}, "score", {{ instructions }}, {{ levels }}) {{ block }}
    end

    # :nodoc:
    macro declare_question_macro(type, name, kind, instructions, criteria, &block)
      {% if block && !criteria.is_a?(NilLiteral) && !criteria.is_a?(Nop) %}
        {% raise "Pass question criteria or a block, not both" %}
      {% end %}
      {{ type }}.declare_question({{ name }}, {{ kind }},
        ::CrystalLLM::Judge.deferred({{ type }}, {{ instructions }}),
        {% if block %}::CrystalLLM::Judge.deferred({{ type }}) {{ block }}{% else %}::CrystalLLM::Judge.deferred({{ type }}, {{ criteria }}){% end %})
      {% reader = name.id %}
      {% if (name.is_a?(SymbolLiteral) || name.is_a?(StringLiteral)) && reader.stringify =~ /\A[a-z_][A-Za-z0-9_]*\z/ %}
        {% ::CrystalLLM::Judge::TYPED_READERS << {type.id, reader, kind} %}
      {% end %}
    end

    # The typed readers the question macros declare, as
    # `{judge class, question name, question type}`, defined on each judge
    # class's `Judgment` once the program is read.
    #
    # :nodoc:
    TYPED_READERS = [] of Nil

    macro finished
      {% judgment = parse_type("::CrystalLLM::Judgment").resolve %}
      {% answers = {"probability" => "::CrystalLLM::Probability".id, "choice" => "::CrystalLLM::Choice".id, "score" => "::CrystalLLM::Score".id} %}
      {% for entry in TYPED_READERS %}
        {% unless ([judgment] + judgment.ancestors).any?(&.has_method?(entry[1])) %}
          class ::{{ entry[0] }}::Judgment
            # Returns the answer to the `{{ entry[1] }}` question.
            def {{ entry[1] }} : {{ answers[entry[2]] }}
              fetch({{ entry[1].stringify }}).as({{ answers[entry[2]] }})
            end
          end
        {% end %}
      {% end %}
    end

    # Declares a yes/no question, from values only.
    def self.probability(name : String | Symbol, instructions = nil, criteria = nil)
      declare_question(name, "probability", instructions, criteria)
    end

    # Declares a question selecting one named option, from values only.
    def self.choice(name : String | Symbol, instructions = nil, options = nil)
      declare_question(name, "choice", instructions, options)
    end

    # Declares a question scored against ordered levels, from values only.
    def self.score(name : String | Symbol, instructions = nil, levels = nil)
      declare_question(name, "score", instructions, levels)
    end

    # :nodoc:
    def self.question_definitions : Hash(String, Question)
      declarations.question_definitions
    end

    # :nodoc:
    def self.declare_question(name : String | Symbol, type : String, instructions, criteria)
      question = Question.new(name, type: type, instructions: instructions, criteria: criteria)
      declared = declarations.declared_names
      raise ArgumentError.new("Duplicate question: #{name}") if declared.includes?(name.to_s)

      declared << name.to_s
      question_definitions[name.to_s] = question
      self
    end

    # Judges text, a Hash, an Array, or images passed as `with:` and returns
    # a Judgment. A block or Proc can supply the input. Declared inputs are
    # accepted as keyword arguments; remaining options are forwarded to
    # `#judge`.
    #
    #     TicketTriage.judge do
    #       message "Please refund the duplicate charge today."
    #     end
    def self.judge(input = nil, **options) : ::CrystalLLM::Judgment
      new.judge(input, **options)
    end

    # :ditto:
    def self.judge(input = nil, **options, &) : ::CrystalLLM::Judgment
      new.judge(input, **options) { |data| with data yield data }
    end

    # Judges the supplied input and returns a Judgment. Accepts `model:` and
    # `provider:` overrides, images as `with:`, an isolated `context:`,
    # `provider_options:`, instrumentation `metadata:`, and a usage `owner:`,
    # as `CrystalLLM.with_owner` describes. Additional `questions:` are a
    # Hash keyed by question name, with `type:`, `instructions:`, and
    # `criteria:` (probability), `options:` (choice), or `levels:` (score).
    # The block supplies input only. Input may be omitted when images are
    # supplied.
    #
    #     CrystalLLM.judge("Please help today",
    #       questions: {urgent: {type: :probability, instructions: "Is this urgent?"}})
    #     Receipt.judge(with: "receipt.png")
    def judge(input = nil, *, questions = nil, with sources = nil, context : Context? = nil, metadata = nil,
              owner : Accounting::Usage::Owner? = nil, **options) : ::CrystalLLM::Judgment
      self.class.judgment_class.new(run_judgment(Data.copy(input), questions, sources, context, metadata, owner, options))
    end

    # :ditto:
    def judge(input = nil, *, questions = nil, with sources = nil, context : Context? = nil, metadata = nil,
              owner : Accounting::Usage::Owner? = nil, **options, &) : ::CrystalLLM::Judgment
      raise ArgumentError.new("Pass judgment input or a block, not both") unless input.nil?

      data = RESOLVING.with(self) { Builder.build(self) { |builder| with builder yield builder } }
      self.class.judgment_class.new(run_judgment(data, questions, sources, context, metadata, owner, options))
    end

    private def run_judgment(data : Data::Value, questions, sources, context : Context?, metadata,
                             owner : Accounting::Usage::Owner?, options : T) : ::CrystalLLM::Judgment forall T
      {% for key in T.keys %}
        {% unless %w[model provider assume_model_exists provider_options].includes?(key.stringify) %}
          {% raise "Unknown judgment option: #{key}" %}
        {% end %}
      {% end %}
      input, definitions, resolved = RESOLVING.with(self) do
        settings = self.class.model_options.dup
        settings["provider_options"] = self.class.declared_provider_options
        options.each { |key, value| settings[key.to_s] = Data.copy(value) }
        {Data.resolve(data, self), resolve_questions(questions), settings.transform_values { |value| Data.resolve(value, self) }}
      end

      ::CrystalLLM::Judgment.judge(input.raw.is_a?(String) ? input.as_s : input, questions: definitions, with: sources,
        model: setting_string(resolved, "model"), provider: setting_string(resolved, "provider"),
        assume_model_exists: setting_bool(resolved, "assume_model_exists"),
        provider_options: resolved["provider_options"]?.try(&.as_h?), metadata: metadata, context: context,
        owner: owner)
    end

    private def resolve_questions(questions) : Hash(String, Question)
      questions = Data.copy(questions, self)
      questions = JSON::Any.new({} of String => JSON::Any) if questions.raw.nil?
      fields = questions.as_h? || raise ArgumentError.new("Questions must be a Hash")

      definitions = self.class.question_definitions.dup
      fields.each do |name, definition|
        raise ArgumentError.new("Duplicate question: #{name}") if definitions.has_key?(name)

        definitions[name] = Question.from_h(name, definition)
      end
      raise ArgumentError.new("A judgment needs at least one question") if definitions.empty?

      definitions.transform_values(&.resolve(self))
    end

    private def setting_string(settings : Hash(String, JSON::Any), key : String) : String?
      value = settings[key]?
      return if value.nil? || value.raw.nil?

      value.as_s? || raise ArgumentError.new("The judgment #{key} must be a String, got #{value.to_json}")
    end

    private def setting_bool(settings : Hash(String, JSON::Any), key : String) : Bool
      value = settings[key]?
      return false if value.nil? || value.raw.nil?

      value.as_bool? || raise ArgumentError.new("The judgment #{key} must be true or false, got #{value.to_json}")
    end
  end
end
