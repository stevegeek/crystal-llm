# ported from lib/ruby_llm/evaluation.rb @ ruby_llm 2.2.3
require "json"
require "uuid"
require "./evaluation/returned"
require "./evaluation/assertions"
require "./evaluation/case"
require "./evaluation/dataset"
require "./evaluation/result"
require "./evaluation/trial"
require "./evaluation/report"
require "./evaluation/evidence"
require "./evaluation/evaluator"
require "./evaluation/reviewer"
require "./evaluation/runner"

module CrystalLLM
  # Defines reusable evaluations with a dataset, semantic criteria, and
  # assertions. Datasets default to `app/evals/<class_name>.yml`, `.yaml`,
  # `.json`, or `.jsonl`. Without declared criteria, evaluates correctness
  # against each case's `expected_output`.
  #
  #     class SupportEvaluation < CrystalLLM::Evaluation
  #       def perform(input)
  #         SupportAgent.new.ask(input.as_s)
  #       end
  #     end
  #
  #     SupportEvaluation.run.save("tmp/support.json")
  #
  # Divergences from ruby_llm:
  # - `perform` receives the case's inputs as a `JSON::Any` copy. Inside the
  #   evaluation, `result` and `output` have the type `perform` returns (the
  #   output of a conversation or Message is its content, a `String?`); a
  #   Trial keeps them as `Returned` values.
  # - Before perform completes, `result` and `output` are nil and
  #   `messages` and `tool_calls` empty (ruby_llm raises NoMethodError).
  # - The assertions are CrystalLLM's own counterpart of Minitest's (see
  #   `Assertions`), and a failure is an `Assertions::Failure`.
  # - Statuses and criterion names are Strings.
  # - A missing `perform` raises ArgumentError when the run starts, decided
  #   when the evaluation class compiles.
  # - Spec integration: `require "crystal_llm/evaluation/spec"` (ruby_llm's
  #   `Evaluation::RSpec` and `Evaluation::Minitest`).
  class Evaluation
    # :nodoc:
    CORRECTNESS = "The answer agrees with the expected output"

    # What an evaluation class declares. A subclass starts from a copy of
    # its parent's, except the names it declared itself.
    #
    # :nodoc:
    class Declarations
      property dataset : Dataset::Source? = nil
      property evaluator : Evaluator | Bool | Nil = nil
      property definitions = {} of String => Definition
      property adapters = [] of Evidence::Adapter
      property declared_names = [] of String

      def inherit : Declarations
        copy = Declarations.new
        copy.dataset = dataset
        copy.evaluator = evaluator
        copy.definitions = definitions.dup
        copy.adapters = adapters.dup
        copy
      end
    end

    @@declarations : Declarations? = nil

    # :nodoc:
    def self.declarations : Declarations
      @@declarations ||= Declarations.new
    end

    macro inherited
      @@declarations : ::CrystalLLM::Evaluation::Declarations? = nil

      # :nodoc:
      def self.declarations : ::CrystalLLM::Evaluation::Declarations
        @@declarations ||= {{ @type.superclass }}.declarations.inherit
      end

      # Copies the parent's declarations now, as ruby_llm's `inherited` does.
      declarations

      # Returns the original value returned by perform, with the type
      # perform returns, or nil before it completed.
      def result
        returned.try(&.value(typeof(perform(::JSON::Any.new(nil)))))
      end

      # Returns the primary answer or value extracted from result: the last
      # assistant answer of a conversation, the content of a Message,
      # otherwise result itself. Nil before perform completed.
      def output
        evidence.try(&.output.value(typeof(::CrystalLLM::Evaluation::Evidence.output_sample(perform(::JSON::Any.new(nil))))))
      end
    end

    # Sets the dataset: a path, an Enumerable of cases or rows, a Hash with
    # `cases`, or a block returning cases. With no argument, returns the
    # configured source. The default is discovered by class name.
    def self.dataset : Dataset::Source?
      declarations.dataset
    end

    # :ditto:
    def self.dataset(source) : Dataset::Source
      declarations.dataset = Dataset.source(source)
    end

    # :ditto:
    def self.dataset(source = nil, &block : -> T) : Dataset::Source forall T
      raise ArgumentError.new("Pass a dataset or a block, not both") unless source.nil?

      declarations.dataset = Dataset.source(block)
    end

    # Sets the default evaluator: a model id, a Model, an Agent class, or a
    # Judge class.
    # Model keywords accept `provider`, `protocol`, `context`, and
    # `assume_model_exists` as Chat does. Without a declaration, uses the
    # default chat model and the built-in reviewer. Pass false to disable
    # model grading and run only assertions. With no arguments, returns the
    # evaluator, or false.
    #
    #     evaluator model: "gpt-5-mini", provider: :openai
    #     evaluator AnswerQuality
    #     evaluator PolicyReviewer
    #     evaluator false
    def self.evaluator(target = nil, **options) : Evaluator | Bool
      if target.nil? && options.empty?
        current = declarations.evaluator
        return current unless current.nil?

        return declarations.evaluator = Evaluator.new
      end
      if target == false
        raise ArgumentError.new("A disabled evaluator cannot have model options") unless options.empty?

        return declarations.evaluator = false
      end

      declarations.evaluator = Evaluator.new(target, **options)
    end

    # Declares a semantic criterion. A minimum applies to a native
    # probability or score; without one, numeric decisions are measured but
    # do not count as passes. Omit instructions to set a minimum on a
    # question already defined by a Judge. Declared criteria replace
    # implicit correctness. Use `evaluation :correctness` without
    # instructions to include the built-in reference comparison explicitly.
    # Supply *evaluator* to override the class evaluator for this criterion.
    #
    #     evaluation :grounded, "Every claim is supported by the documents in metadata"
    #     evaluation :correct, minimum: 0.8
    def self.evaluation(name : String | Symbol, instructions : String? = nil, *, minimum : Number? = nil,
                        evaluator = nil) : Nil
      validate_criterion(name, minimum)
      name = name.to_s
      declared = declarations.declared_names
      raise ArgumentError.new("Duplicate evaluation: #{name}") if declared.includes?(name)

      declared << name
      backend = evaluator.nil? || evaluator == false ? nil : Evaluator.new(evaluator)
      definitions[name] = Definition.new(name, instructions, minimum.try(&.to_f64), backend)
      nil
    end

    # Converts a custom result into evaluation evidence. The original stays
    # available as `result`.
    #
    #     adapt Invoice do |invoice|
    #       {total: invoice.total, currency: invoice.currency}
    #     end
    def self.adapt(type : T.class, &block : T -> U) : Nil forall T, U
      adapter = Evidence::Adapter::Of(T, U).new(&block)
      adapters.reject! { |existing| existing.type_name == adapter.type_name }
      adapters << adapter
      nil
    end

    # Returns the dataset cases without running the application or its
    # evaluators. Supply *only* to select one or more case names, raising
    # when any name is missing.
    def self.cases(*, dataset = nil, only = nil) : Array(Case)
      loaded = dataset.nil? ? Dataset.load(self.dataset, name: name) : Dataset.load(dataset, name: name)
      return loaded if only.nil?

      names = only.is_a?(Array) ? only.map(&.to_s) : [only.to_s]
      missing = names - loaded.map(&.name)
      if !missing.empty? || names.empty?
        raise ArgumentError.new("Unknown evaluation cases: #{missing.join(", ")}")
      end

      loaded.select { |test_case| names.includes?(test_case.name) }
    end

    # Executes fresh instances for every case and repetition and returns an
    # `Evaluation::Report`. A supplied dataset overrides discovery for this
    # run. Configuration errors raise; task, assertion, and evaluator
    # failures are recorded per case. Yields each completed Trial before
    # starting the next; exceptions from the block propagate. Supply *id* to
    # correlate reports and instrumentation with an application record or
    # job.
    def self.run(*, dataset = nil, only = nil, repetitions : Int = 1, id = nil) : Report
      run(dataset: dataset, only: only, repetitions: repetitions, id: id) { }
    end

    # :ditto:
    def self.run(*, dataset = nil, only = nil, repetitions : Int = 1, id = nil, &block : Trial ->) : Report
      validate_run(repetitions)
      id = (id || UUID.random).to_s
      raise ArgumentError.new("An evaluation run id cannot be empty") if id.empty?

      cases = self.cases(dataset: dataset, only: only)
      groups = evaluation_groups(cases)
      definitions = groups.flat_map do |backend, criteria|
        criteria.map { |criterion| criterion.to_h.merge({"evaluator" => JSON::Any.new(backend.description)}) }
      end
      started_at = Time.utc
      name = self.name
      payload = Support::Instrumentation::Payload{
        "evaluation_id" => id, "evaluation_name" => name, "total" => cases.size * repetitions.to_i32,
        "completed" => 0, "started_at" => started_at,
      }
      CrystalLLM.instrument("evaluation.crystal_llm", payload) do |event|
        trials = [] of Trial
        cases.each do |test_case|
          repetitions.times do |index|
            trial = run_trial(test_case, index.to_i32 + 1, groups, event)
            block.call(trial)
            trials << trial
          end
        end
        report = Report.new(name: name, trials: trials, id: id, started_at: started_at, definitions: definitions)
        event["report"] = report
        report
      end
    end

    # :nodoc:
    def self.definitions : Hash(String, Definition)
      declarations.definitions
    end

    # :nodoc:
    def self.adapters : Array(Evidence::Adapter)
      declarations.adapters
    end

    # :nodoc:
    def self.error_data(error : Exception) : JSON::Any
      JSON::Any.new({"class" => JSON::Any.new(error.class.name), "message" => JSON::Any.new(error.message)})
    end

    private def self.run_trial(test_case : Case, repetition : Int32, groups : Hash(Evaluator, Array(Definition)),
                               run : Support::Instrumentation::Payload) : Trial
      payload = Support::Instrumentation::Payload.new
      %w[evaluation_id evaluation_name total].each { |key| payload[key] = run[key]? }
      payload["case"] = test_case.name
      payload["repetition"] = repetition
      CrystalLLM.instrument("evaluation_trial.crystal_llm", payload) do |event|
        trial = new.run_case(test_case, repetition, groups, run_id: run["evaluation_id"].as(String))
        completed = run["completed"].as(Int32) + 1
        run["completed"] = completed
        event["completed"] = completed
        event["trial"] = trial
        trial
      end
    end

    private def self.validate_run(repetitions : Int) : Nil
      {% begin %}
        {% performs = ([@type] + @type.ancestors).any? { |type| type != ::CrystalLLM::Evaluation && type.methods.any? { |method| method.name == "perform" } } %}
        {% unless performs %}
          raise ArgumentError.new("Define perform(input) in your evaluation")
        {% end %}
      {% end %}
      if evaluator == false && !definitions.empty?
        raise ArgumentError.new("Cannot declare semantic evaluations with evaluator false")
      end
      return if repetitions.positive?

      raise ArgumentError.new("Repetitions must be a positive Integer")
    end

    private def self.validate_criterion(name : String | Symbol, minimum : Number?) : Nil
      raise ArgumentError.new("An evaluation name cannot be empty") if name.to_s.empty?
      return if minimum.nil? || minimum.to_f64.finite?

      raise ArgumentError.new("Minimum must be a finite number")
    end

    private def self.evaluation_groups(cases : Array(Case)) : Hash(Evaluator, Array(Definition))
      default = evaluator
      return {} of Evaluator => Array(Definition) unless default.is_a?(Evaluator)

      all = {} of String => Definition
      default.question_names.each { |question| all[question] = Definition.new(question) }
      all.merge!(definitions)
      all["correctness"] = Definition.new("correctness") if all.empty?
      groups = all.values.group_by { |definition| definition.evaluator || default }
      groups.to_h do |backend, criteria|
        {backend, criteria.map { |criterion| prepare_criterion(backend, criterion, cases) }}
      end
    end

    private def self.prepare_criterion(backend : Evaluator, criterion : Definition, cases : Array(Case)) : Definition
      existing = backend.question_names.includes?(criterion.name)
      raise ArgumentError.new("Duplicate Judge question: #{criterion.name}") if existing && criterion.instructions
      return criterion if existing || !criterion.instructions.to_s.empty?

      if criterion.name == "correctness" && criterion.instructions.nil?
        return criterion.with_instructions(correctness_instructions(cases))
      end

      raise ArgumentError.new("Missing instructions: #{criterion.name}")
    end

    private def self.correctness_instructions(cases : Array(Case)) : String
      missing = cases.reject(&.expected_output?).map(&.name)
      unless missing.empty?
        raise ArgumentError.new("Correctness requires expected_output for cases: #{missing.join(", ")}")
      end

      CORRECTNESS
    end

    # Returns the current case's input.
    getter input : JSON::Any = JSON::Any.new(nil)

    # Returns the current case's reference output: JSON null when the case
    # has none.
    getter expected_output : JSON::Any = JSON::Any.new(nil)

    # Returns the current case's metadata.
    getter metadata : JSON::Any = JSON::Any.new({} of String => JSON::Any)

    @returned : Returned? = nil
    @evidence : Evidence? = nil
    @assertion_context : Assertions? = nil

    # Runs the application under evaluation. Override in your evaluation
    # class; *input* is the case's inputs.
    def perform(input)
      raise NotImplementedError.new("Define perform(input) in your evaluation")
    end

    # Runs assertions after perform. Override to use `assert`, `refute`,
    # and the rest of the family (see `Assertions`).
    def assertions
    end

    # Runs before perform on each fresh case instance. Override for
    # application fixtures.
    def setup
    end

    # Runs after each case, even when setup, perform, or an assertion fails.
    def teardown
    end

    # Returns retained messages from a Chat, Agent, or Message result.
    def messages : Array(Message)
      evidence.try(&.messages) || [] of Message
    end

    # Returns tool calls recorded in the returned conversation or message.
    def tool_calls : Array(ToolCall)
      evidence.try(&.tool_calls) || [] of ToolCall
    end

    {% for name in Assertions::METHODS %}
      delegate {{ name.id }}, to: assertion_context
    {% end %}

    # :nodoc:
    def run_case(test_case : Case, repetition : Int32, groups : Hash(Evaluator, Array(Definition)), *,
                 run_id : String) : Trial
      Runner.new(self, test_case, repetition, groups, run_id: run_id).run
    end

    # :nodoc:
    def prepare(test_case : Case) : Nil
      @input = JSON.parse(test_case.inputs.to_json)
      @expected_output = test_case.expected_output
      @metadata = test_case.metadata
    end

    # :nodoc:
    def execute : Evidence
      value = perform(input)
      @returned = Returned.of(value)
      @evidence = Evidence.new(value, adapters: self.class.adapters)
    end

    # What perform returned, kept with its type.
    #
    # :nodoc:
    def returned : Returned?
      @returned
    end

    # :nodoc:
    def evidence : Evidence?
      @evidence
    end

    # :nodoc:
    def assertion_context : Assertions
      @assertion_context ||= Assertions.new
    end

    # :nodoc:
    def assertion_count : Int32
      @assertion_context.try(&.assertions) || 0
    end
  end
end
