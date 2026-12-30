# ported from lib/ruby_llm/judge/question.rb @ ruby_llm 2.3.0
require "json"

module CrystalLLM
  class Judge
    # One question of a judgment: its name, its type ("probability",
    # "choice", or "score"), its instructions, and its criteria (the yes and
    # no descriptions of a probability, the options of a choice, the levels
    # of a score).
    #
    # A judgment hands the protocols resolved questions, whose
    # `instructions` and `criteria` are `JSON::Any`.
    #
    # Divergences from ruby_llm:
    # - Names and types are Strings (a Symbol given becomes one), and
    #   `instructions` and `criteria` are judgment data (`Data::Value`).
    # - A choice's options must be named by Strings or Symbols. A Hash given
    #   with `true` or `false` keys is refused when the question is built
    #   from it; one a block or Proc returns arrives with those keys as the
    #   Strings "true" and "false" (see `Data`), which name options.
    #
    # :nodoc:
    class Question
      CRITERIA_KEYS = {"probability" => "criteria", "choice" => "options", "score" => "levels"}

      getter name : String
      getter type : String
      getter instructions : Data::Value
      getter criteria : Data::Value

      @boolean_keys : Bool

      def initialize(name : String | Symbol, *, type, instructions = nil, criteria = nil)
        initialize(name, type: type, instructions: Data.copy(instructions), criteria: Data.copy(criteria),
          boolean_keys: Question.boolean_keys?(criteria))
      end

      def initialize(name : String | Symbol, *, type, instructions = nil, criteria = nil, &block : -> _)
        raise ArgumentError.new("Pass question criteria or a block, not both") unless criteria.nil?

        initialize(name, type: type, instructions: instructions, criteria: block)
      end

      # :nodoc:
      def initialize(name : String | Symbol, *, type, instructions : Data::Value, criteria : Data::Value,
                     boolean_keys : Bool)
        Question.validate_name!(name)
        unless (type.is_a?(String) || type.is_a?(Symbol)) && CRITERIA_KEYS.has_key?(type.to_s)
          raise ArgumentError.new("Unknown judgment type: #{type.inspect}")
        end

        @name = name.to_s
        @type = type.to_s
        @instructions = instructions
        @criteria = criteria
        @boolean_keys = boolean_keys
      end

      # Builds a question from its definition: a Hash with `type`, optional
      # `instructions`, and the criteria under the key its type names
      # (`criteria`, `options`, or `levels`).
      def self.from_h(name : String | Symbol, definition : JSON::Any) : Question
        fields = definition.as_h? || raise ArgumentError.new("Each question must be a Hash")
        from_fields(name, fields.transform_values(&.as(Data::Value)), false)
      end

      # :ditto:
      def self.from_h(name : String | Symbol, definition : Hash | NamedTuple) : Question
        fields = {} of String => Data::Value
        boolean_keys = false
        definition.each do |key, value|
          fields[key.to_s] = Data.copy(value)
          boolean_keys ||= boolean_keys?(value) unless key.to_s.in?("type", "instructions")
        end
        from_fields(name, fields, boolean_keys)
      end

      # :ditto:
      def self.from_h(name : String | Symbol, definition) : Question
        raise ArgumentError.new("Each question must be a Hash")
      end

      private def self.from_fields(name : String | Symbol, fields : Hash(String, Data::Value),
                                   boolean_keys : Bool) : Question
        type = fields["type"]?
        type_name = type.as?(JSON::Any).try(&.as_s?)
        key = type_name.try { |value| CRITERIA_KEYS[value]? }
        raise ArgumentError.new("Unknown judgment type: #{describe_type(type)}") unless key && type_name

        extra = fields.keys - ["type", "instructions", key]
        raise ArgumentError.new("Unknown question options: #{extra.join(", ")}") unless extra.empty?

        new(name, type: type_name, instructions: fields["instructions"]? || JSON::Any.new(nil),
          criteria: fields[key]? || JSON::Any.new(nil), boolean_keys: boolean_keys)
      end

      private def self.describe_type(type : Data::Value?) : String
        case type
        when JSON::Any then type.raw.nil? ? "nil" : type.to_json
        when nil       then "nil"
        else                "a block"
        end
      end

      # Returns a copy whose instructions and criteria are resolved against
      # *scope*, the judge, and checks it.
      def resolve(scope : Judge) : Question
        resolved = Question.new(name, type: type, instructions: Data.resolve(instructions, scope),
          criteria: Data.resolve(criteria, scope), boolean_keys: @boolean_keys)
        resolved.validate!
        resolved
      end

      # Raises ArgumentError unless the instructions and criteria suit the
      # question's type.
      def validate!
        unless Data.description?(instructions)
          raise ArgumentError.new("Question instructions must be text, a Hash, an Array, or nil")
        end

        case type
        when "probability" then validate_probability!
        when "choice"      then validate_choice!
        when "score"       then validate_score!
        end
      end

      # Returns the resolved instructions. Raises ArgumentError when they
      # still wait on a judgment.
      def instructions_data : JSON::Any
        Data.resolved(instructions)
      end

      # Returns the resolved criteria, or nil when there are none. Raises
      # ArgumentError when they still wait on a judgment.
      def criteria_data : JSON::Any?
        criteria = Data.resolved(self.criteria)
        criteria unless criteria.raw.nil?
      end

      def inspect(io : IO) : Nil
        io << "#<CrystalLLM::Judge::Question name=" << name.inspect << " type=" << type.inspect << '>'
      end

      # :nodoc:
      def self.validate_name!(name : String | Symbol) : Nil
        raise ArgumentError.new("A question name cannot be empty") if name.to_s.empty?
      end

      # :nodoc:
      def self.boolean_keys?(value : Hash) : Bool
        value.each_key.any?(Bool)
      end

      # :ditto:
      def self.boolean_keys?(value) : Bool
        false
      end

      private def validate_probability!
        criteria = criteria_data
        return if criteria.nil?

        outcomes = criteria.as_h?
        unless outcomes && (outcomes.keys - %w[yes no true false]).empty?
          raise ArgumentError.new("Probability criteria must describe yes and no")
        end

        positive = %w[yes true]
        aliases = outcomes.keys.map { |key| positive.includes?(key) }
        raise ArgumentError.new("Probability criteria contain duplicate outcomes") unless aliases.uniq.size == aliases.size

        validate_descriptions!(outcomes.values)
      end

      private def validate_choice!
        options = criteria_data.try(&.as_h?)
        raise ArgumentError.new("A choice needs a nonempty Hash of options") unless options && !options.empty?
        if @boolean_keys || options.keys.any?(&.empty?)
          raise ArgumentError.new("Choice options must have nonempty String or Symbol names")
        end

        validate_descriptions!(options.values)
      end

      private def validate_score!
        levels = criteria_data.try(&.as_a?)
        raise ArgumentError.new("A score needs a nonempty Array of levels") unless levels && !levels.empty?

        validate_descriptions!(levels)
      end

      private def validate_descriptions!(values : Array(JSON::Any)) : Nil
        return if values.all? { |value| Data.description?(value) }

        raise ArgumentError.new("Descriptions must be text, a Hash, an Array, or nil")
      end
    end
  end
end
