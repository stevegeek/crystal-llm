# ported from lib/ruby_llm/judgment.rb @ ruby_llm 2.3.0
module CrystalLLM
  # The typed answers to a set of questions, with model identity and
  # accounting. Obtain one through `CrystalLLM.judge` or `Judge.judge`.
  #
  #     judgment["urgent"].as(CrystalLLM::Probability).probability
  #     judgment["department"].as(CrystalLLM::Choice).choice
  #     judgment["frustration"].as(CrystalLLM::Score).score
  #
  # Named answers are available as readers (`judgment.urgent`). Use `#[]`
  # or `#fetch` for dynamic names or names that conflict with existing
  # methods, such as `#model`.
  #
  # A judge class returns its own subclass, `<JudgeClass>::Judgment`, with
  # a typed reader per question its class body declares, so
  # `Urgency.judge(input).urgent.probability` reads as in ruby_llm.
  #
  # A question the provider declined to answer has a Refusal as its answer,
  # which a typed reader cannot return: read it with `#[]` or `#answers`.
  #
  # Divergences from ruby_llm:
  # - Answer names are Strings, and an answer is the union `Answer`, to be
  #   narrowed with `.as` or `case`, except through a judge class's typed
  #   readers.
  # - An untyped reader is resolved when it is called: a name with no
  #   answer raises KeyError (ruby_llm: NoMethodError), and `responds_to?`
  #   does not know the names.
  class Judgment
    # One typed answer.
    alias Answer = Probability | Choice | Score | Refusal

    include Enumerable({String, Answer})
    include Support::Inspectable
    include Accounting::Usage::Result

    # Returns the answers keyed by their declared names.
    getter answers : Hash(String, Answer)

    # Returns the actual model ID reported by the provider.
    getter model : String?

    # Returns the original provider response.
    getter raw : Transport::Response | JSON::Any | Nil

    @tokens : Tokens
    @model_info : Model?

    # :nodoc:
    def initialize(*, answers : Hash, @model : String?, tokens : Tokens? = nil,
                   @raw : Transport::Response | JSON::Any | Nil = nil, @model_info : Model? = nil)
      @answers = answers.to_h { |name, answer| {name.to_s, answer.as(Answer)} }
      @tokens = tokens || Tokens.new
    end

    # Copies *judgment*, accounting included, so a judge class can return
    # it as its own `Judgment` subclass with typed readers.
    #
    # :nodoc:
    def initialize(judgment : Judgment)
      @answers = judgment.answers
      @model = judgment.model
      @raw = judgment.raw
      @tokens = judgment.@tokens
      @model_info = judgment.@model_info
      self.crystal_llm_usage_entries = judgment.crystal_llm_usage_entries
    end

    # Returns the named answer, accepting a String or Symbol, or nil if
    # absent.
    def [](name : String | Symbol) : Answer?
      answers[name.to_s]?
    end

    # Returns the named answer or raises KeyError if it is absent.
    def fetch(name : String | Symbol) : Answer
      answers[name.to_s]
    end

    # Yields each question name and answer.
    def each(& : {String, Answer} ->)
      answers.each { |name, answer| yield({name, answer}) }
    end

    # Returns token usage across all provider attempts.
    def tokens : Tokens
      crystal_llm_usage_entries.empty? ? @tokens : crystal_llm_usage_tokens
    end

    # Returns cost across all provider attempts, preserving unknown amounts.
    def cost : Cost
      return crystal_llm_usage_cost unless crystal_llm_usage_entries.empty?

      Cost.new(tokens: tokens, model: @model_info)
    end

    # Returns the model, typed answers, token usage, and cost as a Hash.
    def to_h : Hash(String, JSON::Any)
      {
        "model"   => JSON::Any.new(model),
        "answers" => JSON::Any.new(answers.transform_values { |answer| JSON::Any.new(answer.to_h) }),
        "tokens"  => JSON::Any.new(tokens.to_h),
        "cost"    => JSON::Any.new(cost.to_h),
      }
    end

    # :nodoc:
    def inspect_attributes
      {model: model, answers: answers.keys}
    end

    # *questions* maps each question's name to the resolved question, as
    # `Judge#judge` builds them.
    #
    # :nodoc:
    def self.judge(input : JSON::Any | String | Nil, *, questions : Hash(String, Judge::Question), with sources = nil,
                   model : String? = nil, provider : String | Symbol | Nil = nil, context : Context? = nil,
                   assume_model_exists : Bool = false, provider_options = nil, metadata = nil,
                   owner : Accounting::Usage::Owner? = nil) : Judgment
      config = context.try(&.config) || CrystalLLM.config
      attachments = Attachment.wrap(sources, config: config)
      validate_input!(input, attachments)
      # ruby_llm: `model || config.default_judgment_model`. The option always
      # holds a model id here, so only a blank one leaves a judgment without.
      if model.nil? && config.default_judgment_model.blank?
        raise ArgumentError.new("A judgment requires a model")
      end

      provider_options = Accounting::Fields.hash(provider_options)
      Accounting::Operation(Judgment).new(
        "judgment", model, operation: :judge, default: :default_judgment_model, provider: provider,
        assume_model_exists: assume_model_exists, context: context, owner: owner
      ).run(question_count: questions.size, attachment_count: attachments.size, provider_options: provider_options,
        metadata: Accounting::Fields.hash?(metadata)) do |provider_instance, judgment_model|
        provider_instance.judge(input, questions: questions, model: judgment_model, with: attachments,
          provider_options: provider_options)
      end
    end

    private def self.validate_input!(input : JSON::Any | String | Nil, attachments : Array(Attachment)) : Nil
      case input
      when String then return
      when Nil    then return unless attachments.empty?
      when JSON::Any
        raw = input.raw
        return if raw.is_a?(String) || raw.is_a?(Hash) || raw.is_a?(Array) || (raw.nil? && !attachments.empty?)
      end

      raise ArgumentError.new("Judgment input must be text, a Hash, or an Array")
    end

    # A call with no arguments and no block that names no method reads the
    # answer of that name.
    macro method_missing(call)
      {% if call.args.empty? && call.named_args.is_a?(Nop) && call.block.is_a?(Nop) %}
        fetch({{ call.name.stringify }})
      {% else %}
        {% raise "undefined method '#{call.name}' for CrystalLLM::Judgment" %}
      {% end %}
    end
  end
end
