# ported from lib/ruby_llm/evaluation/dataset.rb @ ruby_llm 2.2.3
require "json"
require "yaml"

module CrystalLLM
  class Evaluation
    # Loads the cases of an evaluation: from Cases, Hashes or JSON rows, a
    # Hash with `cases`, a YAML, JSON, or JSONL file, a Proc or block
    # returning any of those, or the file discovered by class name under
    # `app/evals`.
    #
    # Divergences from ruby_llm:
    # - Rows are JSON values (`JSON::Any`) or Crystal Hashes and NamedTuples;
    #   a YAML file is read into JSON values too.
    # - YAML is loaded safely as ruby_llm's `YAML.safe_load_file(path,
    #   aliases: false)` does: an alias, a tag outside YAML's core schema
    #   (such as `!ruby/object`), and a timestamp raise ArgumentError
    #   (ruby_llm: `Psych::AliasesNotEnabled` and `Psych::DisallowedClass`).
    #
    # :nodoc:
    module Dataset
      # ameba:disable Lint/PercentArrays
      CORE_TAGS = %w[
        tag:yaml.org,2002:str tag:yaml.org,2002:int tag:yaml.org,2002:float tag:yaml.org,2002:bool
        tag:yaml.org,2002:null tag:yaml.org,2002:binary tag:yaml.org,2002:seq tag:yaml.org,2002:map
      ]

      # A declared dataset: what `Evaluation.dataset` was given, loaded once
      # per run.
      class Source
        def initialize(@description : String, &@loader : String? -> Array(Case))
        end

        # Returns the cases, discovering the file of the evaluation *name*
        # when the source holds none.
        def rows(name : String?) : Array(Case)
          @loader.call(name)
        end

        def to_s(io : IO) : Nil
          io << @description
        end

        def inspect(io : IO) : Nil
          io << "#<" << self.class.name << " " << @description << ">"
        end
      end

      # Wraps *source* for `Evaluation.dataset`.
      def self.source(source : Source) : Source
        source
      end

      # :ditto:
      def self.source(source : T) : Source forall T
        Source.new(source.is_a?(String | Path) ? source.to_s : T.name) { |name| rows(source, name: name) }
      end

      def self.load(source, *, name : String?) : Array(Case)
        cases = rows(source, name: name)
        raise ArgumentError.new("A dataset cannot be empty") if cases.empty?
        unless cases.map(&.name).uniq.size == cases.size
          raise ArgumentError.new("Dataset case names must be unique")
        end

        cases
      end

      def self.rows(source : Source, *, name : String?) : Array(Case)
        source.rows(name)
      end

      def self.rows(source : Proc, *, name : String?) : Array(Case)
        rows(source.call, name: name)
      end

      def self.rows(source : Nil, *, name : String?) : Array(Case)
        rows(discover(name), name: name)
      end

      def self.rows(source : String | Path, *, name : String?) : Array(Case)
        rows(read(source), name: name)
      end

      def self.rows(source : Hash | NamedTuple, *, name : String?) : Array(Case)
        rows(cases_from_hash(source), name: name)
      end

      def self.rows(source : JSON::Any, *, name : String?) : Array(Case)
        if hash = source.as_h?
          return rows(cases_from_hash(hash), name: name)
        end
        array = source.as_a? || raise ArgumentError.new("A dataset must contain enumerable cases")
        array.map { |row| to_case(row) }
      end

      def self.rows(source : Enumerable | Iterator, *, name : String?) : Array(Case)
        source.map { |row| to_case(row) }.to_a
      end

      def self.rows(source, *, name : String?) : Array(Case)
        raise ArgumentError.new("A dataset must contain enumerable cases")
      end

      def self.cases_from_hash(source : Hash | NamedTuple)
        unknown = source.keys.map(&.to_s).to_a - %w[name cases]
        unless unknown.empty?
          raise ArgumentError.new("Unsupported dataset fields: #{unknown.join(", ")}; declare evaluators in Crystal")
        end

        fetch_cases(source)
      end

      private def self.fetch_cases(source : NamedTuple)
        source[:cases]? || raise KeyError.new("key not found: \"cases\"")
      end

      private def self.fetch_cases(source : Hash)
        source.each { |key, value| return value if key.to_s == "cases" }
        raise KeyError.new("key not found: \"cases\"")
      end

      private def self.to_case(row : Case) : Case
        row
      end

      private def self.to_case(row : JSON::Any) : Case
        Case.from_h(row.as_h? || raise ArgumentError.new("Each dataset case must be a Hash, got #{row.to_json}"))
      end

      private def self.to_case(row : Hash | NamedTuple) : Case
        Case.from_h(row)
      end

      private def self.to_case(row) : Case
        raise ArgumentError.new("Each dataset case must be a Hash or a Case, got #{row.class}")
      end

      # Returns the dataset file of the evaluation *name*: `app/evals/` and
      # the class name as a path, with one of the extensions yml, yaml,
      # json, or jsonl.
      def self.discover(name : String?) : String
        raise ArgumentError.new("An anonymous evaluation needs an explicit dataset") unless name

        filename = Support::Utils.file_path(name)
        root = Path[Prompt.root].parent.join("evals")
        paths = %w[yml yaml json jsonl].map { |extension| root.join("#{filename}.#{extension}").to_s }
        paths.select! { |path| File.file?(path) }
        raise ArgumentError.new("Dataset not found: #{root.join(filename)}.{yml,yaml,json,jsonl}") if paths.empty?
        raise ArgumentError.new("Ambiguous dataset: #{paths.join(", ")}") if paths.size > 1

        paths.first
      end

      def self.read(path : String | Path) : JSON::Any
        path = path.to_s
        case File.extname(path)
        when ".yml", ".yaml" then yaml(File.read(path))
        when ".json"         then JSON.parse(File.read(path))
        when ".jsonl"
          rows = [] of JSON::Any
          File.each_line(path) { |line| rows << JSON.parse(line) unless line.strip.empty? }
          JSON::Any.new(rows)
        else
          raise ArgumentError.new("Unsupported dataset format: #{path}")
        end
      end

      # Reads YAML text into JSON values, refusing aliases, tags outside the
      # core schema, and timestamps.
      def self.yaml(text : String) : JSON::Any
        document = YAML::Nodes.parse(text)
        node = document.nodes.first?
        node ? yaml_value(node) : JSON::Any.new(nil)
      end

      private def self.yaml_value(node : YAML::Nodes::Node) : JSON::Any
        case node
        when YAML::Nodes::Alias
          raise ArgumentError.new("Unknown alias: #{node.anchor} (YAML aliases are not allowed in datasets)")
        when YAML::Nodes::Scalar then yaml_scalar(node)
        when YAML::Nodes::Sequence
          check_tag(node)
          JSON::Any.new(node.nodes.map { |item| yaml_value(item) })
        when YAML::Nodes::Mapping
          check_tag(node)
          entries = {} of String => JSON::Any
          node.nodes.each_slice(2) do |(key, value)|
            entries[yaml_key(key)] = yaml_value(value)
          end
          JSON::Any.new(entries)
        else
          raise ArgumentError.new("Unsupported YAML node: #{node.kind}")
        end
      end

      private def self.yaml_scalar(node : YAML::Nodes::Scalar) : JSON::Any
        check_tag(node)
        case value = YAML::Schema::Core.parse_scalar(node)
        when Time  then raise ArgumentError.new("Tried to load unspecified class: Time")
        when Bytes then JSON::Any.new(String.new(value))
        when Int64, Float64, Bool, String, Nil
          Judge::Data.resolved(Judge::Data.copy(value))
        else
          raise ArgumentError.new("Unsupported YAML value")
        end
      end

      private def self.yaml_key(node : YAML::Nodes::Node) : String
        raise ArgumentError.new("Unknown alias: #{node.anchor} (YAML aliases are not allowed in datasets)") if node.is_a?(YAML::Nodes::Alias)

        key = yaml_value(node).raw
        case key
        when String then key
        when Bool   then key.to_s
        else
          raise ArgumentError.new("Judgment data keys must be Strings, Symbols, or booleans")
        end
      end

      private def self.check_tag(node : YAML::Nodes::Node) : Nil
        tag = node.tag
        return if tag.nil? || tag == "!" || CORE_TAGS.includes?(tag)

        raise ArgumentError.new("Tried to load unspecified class: #{tag}")
      end
    end
  end
end
