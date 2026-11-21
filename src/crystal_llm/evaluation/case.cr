# ported from lib/ruby_llm/evaluation/case.rb @ ruby_llm 2.2.3
require "json"

module CrystalLLM
  class Evaluation
    # One dataset example, with application inputs and optional reference
    # evidence.
    #
    #     CrystalLLM::Evaluation::Case.new(name: "greeting", inputs: "hello", expected_output: "HELLO")
    #
    # Divergences from ruby_llm: inputs, metadata, and the reference are
    # `JSON::Any` copies (see `Judge::Data`), and a case built without
    # `expected_output:` is the one without a reference (ruby_llm checks the
    # keyword's presence).
    class Case
      include Support::Inspectable

      # The fields a dataset row may have.
      FIELDS = %w[name inputs metadata expected_output]

      # Returns the stable case name used to compare runs.
      getter name : String

      # Returns the value passed to `Evaluation#perform`.
      getter inputs : JSON::Any

      # Returns the reference answer: JSON null when none was supplied.
      getter expected_output : JSON::Any

      # Returns application-defined reference evidence and category labels.
      getter metadata : JSON::Any

      @reference_supplied : Bool

      # Creates a case without a reference answer. Inputs and metadata must
      # be JSON-compatible.
      def initialize(*, name, inputs, metadata = nil)
        initialize(name, inputs, metadata, nil, false)
      end

      # Creates a case with a reference answer, which may be nil.
      def initialize(*, name, inputs, expected_output, metadata = nil)
        initialize(name, inputs, metadata, expected_output, true)
      end

      # :nodoc:
      private def initialize(name, inputs, metadata, expected_output, @reference_supplied : Bool)
        @name = name.to_s
        raise ArgumentError.new("A case name cannot be empty") if @name.empty?

        metadata = JSON::Any.new({} of String => JSON::Any) if metadata.nil?
        @metadata = Judge::Data.resolved(Judge::Data.copy(metadata))
        raise ArgumentError.new("Case metadata must be a Hash") unless @metadata.as_h?

        @inputs = Judge::Data.resolved(Judge::Data.copy(inputs))
        @expected_output = Judge::Data.resolved(Judge::Data.copy(expected_output))
      end

      # Builds a case from a dataset row: a Hash with `name`, `inputs`, and
      # optional `metadata` and `expected_output`.
      def self.from_h(row : Hash(String, JSON::Any)) : Case
        unknown = row.keys - FIELDS
        unless unknown.empty?
          raise ArgumentError.new("Unknown case fields: [#{unknown.map { |key| ":#{key}" }.join(", ")}]")
        end
        name = row["name"]? || raise ArgumentError.new("missing keyword: :name")
        inputs = row.has_key?("inputs") ? row["inputs"] : raise ArgumentError.new("missing keyword: :inputs")
        name = name.raw.nil? ? "" : (name.as_s? || name.to_json)
        metadata = row["metadata"]?
        if row.has_key?("expected_output")
          new(name: name, inputs: inputs, expected_output: row["expected_output"], metadata: metadata)
        else
          new(name: name, inputs: inputs, metadata: metadata)
        end
      end

      # :ditto:
      def self.from_h(row : Hash | NamedTuple) : Case
        from_h(Judge::Data.resolved(Judge::Data.copy(row)).as_h)
      end

      # Returns whether a reference was supplied, including an explicit nil.
      def expected_output? : Bool
        @reference_supplied
      end

      # Returns the portable dataset representation of this case.
      def to_h : Hash(String, JSON::Any)
        data = {"name" => JSON::Any.new(name), "inputs" => inputs, "metadata" => metadata}
        data["expected_output"] = expected_output if expected_output?
        data
      end

      # :nodoc:
      def inspect_attributes
        {name: name}
      end
    end
  end
end
