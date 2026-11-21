# ported from the schematist gem, lib/schematist/**/*.rb @ schematist 1.1.0
#
# ruby_llm 2.x describes JSON Schemas (tool parameters, the fields a tool asks
# a person for, structured output) with the external schematist gem. Crystal
# has no such shard, so its DSL lives here, in-tree, as `CrystalLLM::Schema`.
require "json"
require "./support/json_value"

module CrystalLLM
  # A DSL that describes a JSON Schema (Draft 2020-12).
  #
  #     class PersonSchema < CrystalLLM::Schema
  #       string :name, description: "Full name"
  #       integer :age, required: false, minimum: 0
  #       object :address do
  #         string :city
  #       end
  #       array :tags, of: :string
  #       any_of :nickname do
  #         string
  #         null
  #       end
  #     end
  #
  #     PersonSchema.new.to_json_schema
  #     chat.with_schema(PersonSchema)
  #
  # A schema whose shape is only known while the program runs is built with
  # `Schema.build`, which takes the same DSL in a block.
  #
  # Divergences from the gem:
  #
  # - Schematist evaluates DSL blocks with `class_eval` / `instance_eval`. Here
  #   a block runs with the object it describes as its implicit receiver
  #   (`with ... yield`), so it reads the same; the object is also the block's
  #   parameter for code that prefers `object(:address) { |o| o.string :city }`.
  # - Ruby builds an anonymous class for every nested block and for
  #   `Schema.create`. Crystal cannot create classes at run time: a nested
  #   block describes a `Schema::Definition`, and `Schema.build` returns a
  #   Schema instance.
  # - Names are Strings in the document, and may be given as Symbols or
  #   Strings. Schema fragments are `Hash(String, JSON::Any)`.
  # - Values declared as Procs resolve for each instance when it renders,
  #   as in the gem, anywhere a value is taken (`enum: -> { statuses }`,
  #   `description -> { ... }`, inside an Array or Hash). There is no
  #   `instance_exec`: a Proc takes no argument or the schema instance, typed
  #   as its class (`->(schema : TicketSchema) { schema.statuses }`). A Proc
  #   that returns a Proc does not compile. Until it renders, the schema
  #   holds a placeholder (`{"$crystal_llm.deferred": n}`) where the value
  #   goes, and the Procs a program declares are kept for its lifetime.
  class Schema
    # A schema fragment.
    alias Node = Hash(String, JSON::Any)

    PRIMITIVE_TYPES = %w[string number integer boolean null]

    # Annotations describe a schema for humans and tools. They carry no
    # validation weight.
    ANNOTATIONS = {
      "title"       => "title",
      "description" => "description",
      "default"     => "default",
      "examples"    => "examples",
      "deprecated"  => "deprecated",
      "read_only"   => "readOnly",
      "write_only"  => "writeOnly",
    }

    # Core keywords identify a schema and point at other schemas.
    CORE_KEYWORDS = {
      "id"             => "$id",
      "anchor"         => "$anchor",
      "comment"        => "$comment",
      "dynamic_anchor" => "$dynamicAnchor",
      "dynamic_ref"    => "$dynamicRef",
      "vocabulary"     => "$vocabulary",
    }

    DRAFT_2020_12 = "https://json-schema.org/draft/2020-12/schema"

    # Base error class for all schema-related errors.
    class Error < Exception; end

    # Raised when an invalid schema type is specified.
    class InvalidSchemaTypeError < Error
      def initialize(type)
        super("Unknown schema type: #{type}")
      end
    end

    # Raised when an invalid array type is specified.
    class InvalidArrayTypeError < Error; end

    # Raised when an invalid object type is specified.
    class InvalidObjectTypeError < Error; end

    # Raised when a schema definition is invalid.
    class InvalidSchemaError < Error; end

    # Raised when schema validation fails.
    class ValidationError < Error; end

    # Raised when maximum limits are exceeded.
    class LimitExceededError < Error; end

    # The names of every method that declares a schema, used to generate the
    # delegators of the class-level DSL and of conditional branches.
    #
    # :nodoc:
    TYPE_METHODS = %w[string number integer boolean null object array tuple any_of one_of all_of none_of]

    # --- Runtime values (schematist's JsonOutput#resolve_runtime_values) -----

    # Converts DSL values to JSON, holding a Proc's place until the schema
    # renders, and resolves those places for a schema instance.
    #
    # :nodoc:
    module Values
      extend self

      MARKER = "$crystal_llm.deferred"

      @@resolvers = [] of Proc(Schema, JSON::Any)
      @@lock = Mutex.new

      def object(**options) : Node
        node = Node.new
        options.each { |key, value| node[key.to_s] = any(value) }
        node
      end

      def any(value : Proc(*T, R)) : JSON::Any forall T, R
        {% if T.size == 0 %}
          defer(->(_schema : Schema) { Support::JSONValue.any(value.call) })
        {% elsif T.size == 1 %}
          defer(->(schema : Schema) { Support::JSONValue.any(value.call(schema.as({{ T[0] }}))) })
        {% else %}
          {% raise "A schema Proc takes no argument or the schema, got #{T.size} arguments" %}
        {% end %}
      end

      private def defer(resolver : Proc(Schema, JSON::Any)) : JSON::Any
        index = @@lock.synchronize do
          @@resolvers << resolver
          @@resolvers.size - 1
        end
        JSON::Any.new(Node{MARKER => JSON::Any.new(index.to_i64)})
      end

      def any(value : Array | Tuple) : JSON::Any
        list = [] of JSON::Any
        value.each { |item| list << any(item) }
        JSON::Any.new(list)
      end

      def any(value : Hash | NamedTuple) : JSON::Any
        node = Node.new
        value.each { |key, item| node[key.to_s] = any(item) }
        JSON::Any.new(node)
      end

      def any(value : JSON::Any | String | Bool | Number | Symbol | Nil) : JSON::Any
        Support::JSONValue.any(value)
      end

      # Whether *value* holds the place of a Proc.
      def deferred?(value : JSON::Any) : Bool
        value.as_h?.try { |node| node.size == 1 && node[MARKER]?.try(&.as_i64?) } ? true : false
      end

      # Replaces every Proc's place in *value* with what the Proc returns
      # for *schema*.
      def resolve(value : JSON::Any, schema : Schema) : JSON::Any
        if deferred?(value)
          index = value.as_h[MARKER].as_i64
          @@lock.synchronize { @@resolvers[index] }.call(schema)
        elsif node = value.as_h?
          JSON::Any.new(resolve(node, schema))
        elsif list = value.as_a?
          JSON::Any.new(list.map { |item| resolve(item, schema) })
        else
          value
        end
      end

      # :ditto:
      def resolve(node : Node, schema : Schema) : Node
        node.transform_values { |item| resolve(item, schema) }
      end
    end

    # --- Schema builders (schematist's DSL::SchemaBuilders) -------------------

    # :nodoc:
    module Builders
      extend self

      STRING_KEYWORDS = {
        "enum" => "enum", "const" => "const", "description" => "description", "min_length" => "minLength",
        "max_length" => "maxLength", "pattern" => "pattern", "format" => "format",
        "content_encoding" => "contentEncoding", "content_media_type" => "contentMediaType",
      }
      NUMERIC_KEYWORDS = {
        "description" => "description", "format" => "format", "minimum" => "minimum", "maximum" => "maximum",
        "greater_than" => "exclusiveMinimum", "less_than" => "exclusiveMaximum", "multiple_of" => "multipleOf",
        "enum" => "enum", "const" => "const",
      }
      BOOLEAN_KEYWORDS = {"description" => "description", "enum" => "enum", "const" => "const"}
      NULL_KEYWORDS    = {"description" => "description", "enum" => "enum"}
      OBJECT_KEYWORDS  = {
        "min_properties" => "minProperties", "max_properties" => "maxProperties",
        "unevaluated_properties" => "unevaluatedProperties",
      }
      ARRAY_KEYWORDS = {
        "min_items" => "minItems", "max_items" => "maxItems", "unique" => "uniqueItems",
        "unevaluated_items" => "unevaluatedItems",
      }
      COMPOSITION_KEYWORDS = {
        "unevaluated_properties" => "unevaluatedProperties", "unevaluated_items" => "unevaluatedItems",
      }

      def string_schema(options : Node = Node.new, block : Block? = nil) : Node
        primitive("string", STRING_KEYWORDS, options, block)
      end

      def number_schema(options : Node = Node.new, block : Block? = nil) : Node
        primitive("number", NUMERIC_KEYWORDS, options, block)
      end

      def integer_schema(options : Node = Node.new, block : Block? = nil) : Node
        primitive("integer", NUMERIC_KEYWORDS, options, block)
      end

      def boolean_schema(options : Node = Node.new, block : Block? = nil) : Node
        primitive("boolean", BOOLEAN_KEYWORDS, options, block)
      end

      def null_schema(options : Node = Node.new, block : Block? = nil) : Node
        primitive("null", NULL_KEYWORDS, options, block)
      end

      # An object described by `of:` (a reference or a Schema) or by the
      # definition its block filled, with what the block returned.
      def object_schema(options : Node, of, nested : Definition?, returned = nil) : Node
        description = options["description"]?
        schema =
          if of
            described(object_reference(of), description)
          elsif nested
            built_object(nested, returned, description)
          else
            raise InvalidObjectTypeError.new("An object needs a block or an `of:` schema to describe it.")
          end
        take(schema, options, OBJECT_KEYWORDS)
        annotate(schema, options, OBJECT_KEYWORDS.keys + ["description"])
      end

      def array_schema(options : Node, of, block : Block?) : Node
        schema = Node{"type" => JSON::Any.new("array")}
        take(schema, options, {"description" => "description"})
        schema["items"] = array_items(of, block)
        take(schema, options, ARRAY_KEYWORDS)
        annotate(schema, options, ARRAY_KEYWORDS.keys + ["description"], block)
      end

      def tuple_schema(options : Node, of, block : Block) : Node
        schemas = block.schemas
        tail = of ? array_items(of, nil) : nil
        max_items = present(options["max_items"]?)
        unevaluated_items = present(options["unevaluated_items"]?)
        # A tuple is exactly its prefix unless it is given somewhere for the
        # rest to go.
        closed = tail.nil? && unevaluated_items.nil? && max_items.nil?

        schema = Node{"type" => JSON::Any.new("array")}
        take(schema, options, {"description" => "description"})
        schema["prefixItems"] = JSON::Any.new(schemas.dup)
        schema["items"] = tail if tail
        schema["minItems"] = present(options["min_items"]?) || JSON::Any.new(schemas.size.to_i64)
        if closed
          schema["maxItems"] = JSON::Any.new(schemas.size.to_i64)
        elsif max_items
          schema["maxItems"] = max_items
        end
        schema["unevaluatedItems"] = unevaluated_items if unevaluated_items
        annotate(schema, options, %w[description min_items max_items unevaluated_items], block)
      end

      def any_of_schema(options : Node, block : Block) : Node
        composition("anyOf", JSON::Any.new(block.schemas.dup), options, block)
      end

      def one_of_schema(options : Node, block : Block) : Node
        composition("oneOf", JSON::Any.new(block.schemas.dup), options, block)
      end

      def all_of_schema(options : Node, block : Block) : Node
        composition("allOf", JSON::Any.new(block.schemas.dup), options, block)
      end

      def none_of_schema(options : Node, block : Block) : Node
        schemas = block.schemas
        negated = schemas.size == 1 ? schemas.first : JSON::Any.new(Node{"anyOf" => JSON::Any.new(schemas.dup)})
        composition("not", negated, options, block)
      end

      # A pointer to a definition, or to the document itself for `:root`.
      def reference(schema_name : String | Symbol) : Node
        if schema_name.to_s == "root"
          Node{"$ref" => JSON::Any.new("#")}
        else
          Node{"$ref" => JSON::Any.new("#/$defs/#{schema_name}")}
        end
      end

      # What a definition means as a schema: whatever it declared itself to
      # be, or an object built from its properties.
      def schema_for(definition : Definition) : Node
        schema = definition.self_schema.try(&.dup) || object_node(definition)
        merge_schema_keywords(schema, definition)
      end

      # Merges everything a definition collects beyond its properties:
      # annotations, core keywords, key constraints, conditionals. Annotations
      # are defaults, so an option passed to the enclosing builder wins.
      def merge_schema_keywords(schema : Node, definition : Definition) : Node
        merged = definition.annotations.merge(schema)
        merged.merge!(definition.core_keywords)
        merged.merge!(definition.object_keywords)
        merge_conditions(merged, definition)
      end

      def schema_to_inline_schema(schema : Schema.class) : Node
        inline_schema(schema.definition, nil)
      end

      def schema_to_inline_schema(schema : Schema) : Node
        inline_schema(schema.definition, schema.instance_description)
      end

      private def inline_schema(definition : Definition, description : String?) : Node
        schema = object_node(definition)
        if description
          schema["description"] = JSON::Any.new(description)
        elsif (noted = definition.annotations["description"]?) && (noted.as_s? || Values.deferred?(noted))
          schema["description"] = noted
        end
        merge_schema_keywords(schema, definition)
      end

      private def object_node(definition : Definition) : Node
        Node{
          "type"                 => JSON::Any.new("object"),
          "properties"           => JSON::Any.new(definition.properties.dup),
          "required"             => JSON::Any.new(definition.required_properties.map { |name| JSON::Any.new(name) }),
          "additionalProperties" => definition.additional_properties,
        }
      end

      private def merge_conditions(schema : Node, definition : Definition) : Node
        conditions = definition.conditions
        if conditions.size == 1
          schema.merge!(conditions.first)
        elsif conditions.size > 1
          schema["allOf"] = JSON::Any.new(conditions.map { |condition| JSON::Any.new(condition) })
        end

        dependent_required = Node.new
        dependent_schemas = Node.new
        definition.dependencies.each do |property, builder|
          if builder.validations_empty?
            dependent_required[property] = JSON::Any.new(builder.required_fields.map { |name| JSON::Any.new(name) })
          else
            dependent_schemas[property] = JSON::Any.new(builder.to_schema)
          end
        end
        schema["dependentRequired"] = JSON::Any.new(dependent_required) unless dependent_required.empty?
        schema["dependentSchemas"] = JSON::Any.new(dependent_schemas) unless dependent_schemas.empty?
        schema
      end

      private def primitive(type : String, keywords : Hash(String, String), options : Node, block : Block?) : Node
        schema = Node{"type" => JSON::Any.new(type)}
        take(schema, options, keywords)
        annotate(schema, options, keywords.keys, block)
      end

      private def composition(keyword : String, schemas : JSON::Any, options : Node, block : Block) : Node
        schema = Node.new
        take(schema, options, {"description" => "description"})
        schema[keyword] = schemas
        take(schema, options, COMPOSITION_KEYWORDS)
        annotate(schema, options, COMPOSITION_KEYWORDS.keys + ["description"], block)
      end

      private def built_object(nested : Definition, returned, description : JSON::Any?) : Node
        # A block that returned a reference, or a Schema, and declared no
        # property stands for what it returned.
        if nested.properties.empty?
          if returned.is_a?(Node) && returned["$ref"]?
            return described(returned.dup, description)
          elsif returned.is_a?(Schema.class) || returned.is_a?(Schema)
            return described(schema_to_inline_schema(returned), description)
          end
        end

        # The keyword wins over an annotation set inside the block.
        described(schema_for(nested), description)
      end

      private def array_items(of, block : Block?) : JSON::Any
        if block
          block.schemas.first? || raise InvalidArrayTypeError.new("An array block needs to declare the schema of its items.")
        else
          JSON::Any.new(items_of(of))
        end
      end

      private def items_of(of : Symbol | String) : Node
        case name = of.to_s
        when "string"  then string_schema
        when "number"  then number_schema
        when "integer" then integer_schema
        when "boolean" then boolean_schema
        when "null"    then null_schema
        else                reference(name)
        end
      end

      private def items_of(of : Schema.class | Schema) : Node
        schema_to_inline_schema(of)
      end

      private def items_of(of) : Node
        raise InvalidArrayTypeError.new("Invalid array type: #{of.inspect}. Must be a primitive type (:string, " \
                                        ":number, etc.), a symbol reference, a Schema class, or a Schema instance.")
      end

      private def object_reference(of : Symbol | String) : Node
        reference(of)
      end

      private def object_reference(of : Schema.class | Schema) : Node
        schema_to_inline_schema(of)
      end

      private def object_reference(of) : Node
        raise InvalidObjectTypeError.new("Invalid object type: #{of.inspect}. Must be a symbol reference, a " \
                                         "Schema class, or a Schema instance.")
      end

      private def described(schema : Node, description : JSON::Any?) : Node
        schema["description"] = description if description && !description.raw.nil?
        schema
      end

      private def present(value : JSON::Any?) : JSON::Any?
        value unless value.nil? || value.raw.nil?
      end

      # Copies the options *keywords* names into *schema*, under their JSON
      # Schema names, in the order of *keywords*.
      private def take(schema : Node, options : Node, keywords : Hash(String, String)) : Nil
        keywords.each do |option, keyword|
          value = present(options[option]?)
          schema[keyword] = value if value
        end
      end

      # Annotations set inside the block are defaults; options and keyword
      # annotations win over them.
      private def annotate(schema : Node, options : Node, known : Array(String), block : Block? = nil) : Node
        annotated = block ? block.keywords.merge(schema) : schema
        options.each do |option, value|
          next if known.includes?(option)

          keyword = ANNOTATIONS[option]? || raise ArgumentError.new("unknown keyword: :#{option}")
          annotated[keyword] = value
        end
        annotated
      end
    end

    # --- The type methods (schematist's DSL::PrimitiveTypes / ComplexTypes) ---

    # The methods that declare a schema, shared by the two places they can be
    # written: where they declare a property (`Definition`) and where they
    # list schemas (`Block`). Each hands what it built to `emit`.
    #
    # :nodoc:
    module Types
      {% for type in PRIMITIVE_TYPES %}
        def {{ type.id }}(name : String | Symbol | Nil = nil, *, required : Bool = true, requires = nil, **options) : Nil
          emit(name, Builders.{{ type.id }}_schema(Values.object(**options)), required, requires)
        end

        def {{ type.id }}(name : String | Symbol | Nil = nil, *, required : Bool = true, requires = nil, **options, &) : Nil
          block = Block.new
          with block yield block
          emit(name, Builders.{{ type.id }}_schema(Values.object(**options), block), required, requires)
        end
      {% end %}

      def object(name : String | Symbol | Nil = nil, *, of = nil, reference = nil, required : Bool = true,
                 requires = nil, **options) : Nil
        emit(name, Builders.object_schema(Values.object(**options), of || reference, nil), required, requires)
      end

      def object(name : String | Symbol | Nil = nil, *, of = nil, reference = nil, required : Bool = true,
                 requires = nil, **options, &) : Nil
        nested = Definition.new
        returned = with nested yield nested
        schema = Builders.object_schema(Values.object(**options), of || reference, nested, returned)
        emit(name, schema, required, requires)
      end

      def array(name : String | Symbol | Nil = nil, *, of = nil, required : Bool = true, requires = nil,
                **options) : Nil
        emit(name, Builders.array_schema(Values.object(**options), of, nil), required, requires)
      end

      def array(name : String | Symbol | Nil = nil, *, of = nil, required : Bool = true, requires = nil,
                **options, &) : Nil
        block = Block.new
        with block yield block
        emit(name, Builders.array_schema(Values.object(**options), of, block), required, requires)
      end

      def tuple(name : String | Symbol | Nil = nil, *, of = nil, required : Bool = true, requires = nil,
                **options, &) : Nil
        block = Block.new
        with block yield block
        emit(name, Builders.tuple_schema(Values.object(**options), of, block), required, requires)
      end

      {% for type in %w[any_of one_of all_of none_of] %}
        def {{ type.id }}(name : String | Symbol | Nil = nil, *, required : Bool = true, requires = nil, **options, &) : Nil
          block = Block.new
          with block yield block
          emit(name, Builders.{{ type.id }}_schema(Values.object(**options), block), required, requires)
        end
      {% end %}
    end

    # What the block of an array, a tuple, a composition, or a primitive
    # collects: the schemas declared in it, and the keywords set on the schema
    # the block belongs to.
    #
    #     array :tags do
    #       string min_length: 1
    #     end
    class Block
      include Types

      getter schemas = [] of JSON::Any
      getter keywords = Node.new

      # Constrains what an array contains.
      def contains(*, min : Int? = nil, max : Int? = nil, &) : Nil
        block = Block.new
        with block yield block
        @keywords["contains"] = block.schemas.first
        @keywords["minContains"] = JSON::Any.new(min.to_i64) if min
        @keywords["maxContains"] = JSON::Any.new(max.to_i64) if max
      end

      # The schema that accepts every value.
      def any_schema : Nil
        @schemas << JSON::Any.new(true)
      end

      # The schema that accepts no value.
      def no_schema : Nil
        @schemas << JSON::Any.new(false)
      end

      # Adds a schema fragment verbatim.
      def raw(schema) : Nil
        @schemas << Values.any(schema)
      end

      # Describes the content of a string that carries encoded data.
      def content_schema(&) : Nil
        block = Block.new
        with block yield block
        @keywords["contentSchema"] = block.schemas.first
      end

      # Annotations and core keywords set here describe the schema the block
      # belongs to, not the schemas declared inside it.
      {% for name, keyword in {title: "title", description: "description", default: "default", examples: "examples",
                               deprecated: "deprecated", read_only: "readOnly", write_only: "writeOnly", id: "$id",
                               anchor: "$anchor", comment: "$comment", dynamic_anchor: "$dynamicAnchor",
                               dynamic_ref: "$dynamicRef", vocabulary: "$vocabulary"} %}
        def {{ name.id }}(value) : Nil
          @keywords[{{ keyword }}] = Values.any(value)
        end
      {% end %}

      private def emit(name, schema : Node, required : Bool, requires) : Nil
        @schemas << JSON::Any.new(schema)
      end
    end

    # What a schema class is in the gem: the properties, definitions,
    # annotations, and conditionals a schema declares. A Schema subclass has
    # one, and so has every nested `object`, `define`, and conditional block.
    class Definition
      include Types

      getter properties = Node.new
      getter required_properties = [] of String
      getter definitions = Node.new
      getter annotations = Node.new
      getter core_keywords = Node.new
      getter object_keywords = Node.new
      getter conditions = [] of Node
      getter dependencies = {} of String => ConditionalBuilder

      # The name set with `name`, or nil.
      getter schema_name : String? = nil

      @self_schema : Node? = nil
      @additional_properties : JSON::Any? = nil

      # Sets the name the document is titled with.
      def name(name : String | Symbol) : String
        @schema_name = name.to_s
      end

      {% for name, keyword in {title: "title", description: "description", default: "default", examples: "examples",
                               deprecated: "deprecated", read_only: "readOnly", write_only: "writeOnly"} %}
        # Sets the annotation, or returns it without an argument.
        def {{ name.id }}(value) : JSON::Any
          @annotations[{{ keyword }}] = Values.any(value)
        end

        # :ditto:
        def {{ name.id }} : JSON::Any?
          @annotations[{{ keyword }}]?
        end
      {% end %}

      {% for name, keyword in {id: "$id", anchor: "$anchor", comment: "$comment", dynamic_anchor: "$dynamicAnchor",
                               dynamic_ref: "$dynamicRef", vocabulary: "$vocabulary"} %}
        # Sets the core keyword, or returns it without an argument.
        def {{ name.id }}(value) : JSON::Any
          @core_keywords[{{ keyword }}] = Values.any(value)
        end

        # :ditto:
        def {{ name.id }} : JSON::Any?
          @core_keywords[{{ keyword }}]?
        end
      {% end %}

      {% for name, keyword in {min_properties: "minProperties", max_properties: "maxProperties",
                               unevaluated_properties: "unevaluatedProperties",
                               unevaluated_items: "unevaluatedItems"} %}
        # Sets the object keyword, or returns it without an argument.
        def {{ name.id }}(value) : JSON::Any
          @object_keywords[{{ keyword }}] = Values.any(value)
        end

        # :ditto:
        def {{ name.id }} : JSON::Any?
          @object_keywords[{{ keyword }}]?
        end
      {% end %}

      # The schema this definition is, when it is not an object built from
      # properties. Set by calling a type without a name: `string enum: %w[a b]`
      # rather than `string :status`.
      def self_schema(definition : Node) : Node
        @self_schema = definition
      end

      # :ditto:
      def self_schema : Node?
        @self_schema
      end

      # Whether properties beyond the declared ones are allowed: false unless
      # set, true, or a schema they must match.
      def additional_properties(value) : JSON::Any
        @additional_properties = Values.any(value)
      end

      # :ditto:
      def additional_properties : JSON::Any
        @additional_properties || JSON::Any.new(false)
      end

      # :nodoc:
      def additional_properties_set? : Bool
        !@additional_properties.nil?
      end

      # Emits a schema fragment verbatim, for the corners of JSON Schema this
      # DSL does not cover: as the property *name*, or as what this
      # definition is when given the fragment alone.
      def raw(name : String | Symbol, schema, *, required : Bool = true, requires = nil) : Nil
        emit(name, Values.any(schema).as_h, required, requires)
      end

      # :ditto:
      def raw(schema : Hash | NamedTuple) : Nil
        self_schema(Values.any(schema).as_h)
        nil
      end

      # Declares a property that may be null: any of the block's schemas, or
      # null.
      def optional(name : String | Symbol, *, description : String? = nil, &) : Nil
        block = Block.new
        with block yield block
        block.null
        emit(name, Builders.any_of_schema(Support::JSONValue.object(description: description), block), true, nil)
      end

      # Adds a named definition to `$defs`, for `reference` to point at.
      def define(name : String | Symbol, &) : Nil
        nested = Definition.new
        with nested yield nested
        @definitions[name.to_s] = JSON::Any.new(Builders.schema_for(nested))
      end

      # Returns a pointer to the definition *schema_name*, or to the document
      # itself for `:root`.
      def reference(schema_name : String | Symbol) : Node
        Builders.reference(schema_name)
      end

      # Constrains the properties whose names match *pattern*, as JSON
      # Schema's patternProperties.
      def keys_matching(pattern : Regex | String, &) : Nil
        block = Block.new
        with block yield block
        patterns = @object_keywords["patternProperties"]?.try(&.as_h) || Node.new
        patterns[pattern.is_a?(Regex) ? pattern.source : pattern] = block.schemas.first
        @object_keywords["patternProperties"] = JSON::Any.new(patterns)
      end

      # Constrains every property name, as JSON Schema's propertyNames.
      def keys(&) : Nil
        block = Block.new
        with block yield block
        @object_keywords["propertyNames"] = block.schemas.first
      end

      # Applies the block's constraints when *property* is present.
      def dependent(property : String | Symbol, &) : Nil
        builder = ConditionalBuilder.new
        with builder yield builder
        @dependencies[property.to_s] = builder
      end

      # Applies the block's constraints when the properties have the given
      # values, and those of its `otherwise` block when they do not:
      #
      #     given(status: "shipped") { requires :tracking_number }
      def given(**properties : **T, &) : Nil forall T
        raise ArgumentError.new("given requires a condition") if properties.empty?

        conditions = Node.new
        {% for name in T.keys %}
          conditions[{{ name.stringify }}] = JSON::Any.new(Definition.coerce_condition(properties[{{ name.symbolize }}]))
        {% end %}
        if_schema = Node{
          "properties" => JSON::Any.new(conditions),
          "required"   => JSON::Any.new(conditions.keys.map { |name| JSON::Any.new(name) }),
        }
        add_condition(if_schema) { |context| with context yield context }
      end

      # Applies the block's constraints when the document matches *condition*,
      # a schema: `given({required: %w[tax_id]}) { ... }`.
      def given(condition : Hash | NamedTuple, &) : Nil
        add_condition(Values.any(condition).as_h) { |context| with context yield context }
      end

      private def add_condition(if_schema : Node, &) : Nil
        then_builder = ConditionalBuilder.new
        else_builder = ConditionalBuilder.new
        context = ConditionalContext.new(then_builder, else_builder)
        yield context

        condition = Node{"if" => JSON::Any.new(if_schema), "then" => JSON::Any.new(then_builder.to_schema)}
        condition["else"] = JSON::Any.new(else_builder.to_schema) unless else_builder.empty?
        @conditions << condition
      end

      # :nodoc:
      def self.coerce_condition(value : Array) : Node
        Node{"enum" => Values.any(value)}
      end

      # :nodoc:
      def self.coerce_condition(value : Regex) : Node
        Node{"pattern" => JSON::Any.new(value.source)}
      end

      # :nodoc:
      def self.coerce_condition(value : Hash | NamedTuple) : Node
        Values.any(value).as_h
      end

      # :nodoc:
      def self.coerce_condition(value) : Node
        Node{"const" => Values.any(value)}
      end

      # Raises ValidationError when the definitions refer to each other in a
      # circle.
      def validate! : Nil
        Validator.new(self).validate!
      end

      def valid? : Bool
        Validator.new(self).valid?
      end

      # Declares a property when given a name, and what this schema is when
      # not.
      private def emit(name : String | Symbol | Nil, schema : Node, required : Bool, requires) : Nil
        if name.nil?
          self_schema(schema)
        else
          add_property(name.to_s, schema, required, requires)
        end
      end

      private def add_property(name : String, schema : Node, required : Bool, requires) : Nil
        @properties[name] = JSON::Any.new(schema)
        if required
          @required_properties << name unless @required_properties.includes?(name)
        else
          @required_properties.delete(name)
        end
        return if requires.nil?

        builder = ConditionalBuilder.new
        builder.requires(requires)
        @dependencies[name] = builder
      end
    end

    # A branch of a conditional. Backed by a definition, so anything that can
    # be written in a schema can be written in a branch: nested objects,
    # arrays, composition, references, raw fragments. `requires` and
    # `validates` stay as shorthands for the two common cases.
    class ConditionalBuilder
      VALIDATES_KEY_MAP = {
        "type" => "type", "const" => "const", "enum" => "enum", "not_value" => "not", "min_length" => "minLength",
        "max_length" => "maxLength", "pattern" => "pattern", "minimum" => "minimum", "maximum" => "maximum",
      }

      # :nodoc:
      getter definition = Definition.new

      @required = [] of String
      @validations = Node.new

      # Requires properties without saying anything else about them.
      def requires(*fields : String | Symbol) : Nil
        fields.each { |field| @required << field.to_s }
      end

      # :ditto:
      def requires(fields : Enumerable) : Nil
        fields.each { |field| @required << field.to_s }
      end

      def validates(field : String | Symbol, **options : **T) : Nil forall T
        constraints = Node.new
        {% for key in T.keys %}
          {% unless VALIDATES_KEY_MAP[key.stringify] %}
            raise ArgumentError.new("unknown validates option: :{{ key }}")
          {% end %}
          constraints[{{ VALIDATES_KEY_MAP[key.stringify] || "" }}] =
            ConditionalBuilder.constraint({{ key.stringify }}, options[{{ key.symbolize }}])
        {% end %}
        @validations[field.to_s] = JSON::Any.new(constraints)
      end

      # :nodoc:
      def self.constraint(key : String, value : Regex) : JSON::Any
        JSON::Any.new(value.source)
      end

      # :nodoc:
      def self.constraint(key : String, value) : JSON::Any
        case key
        when "type"      then JSON::Any.new(value.to_s)
        when "not_value" then JSON::Any.new(Node{"const" => Values.any(value)})
        else                  Values.any(value)
        end
      end

      def to_schema : Node
        if self_schema = @definition.self_schema
          return self_schema.dup
        end

        schema = Node.new
        properties = branch_properties
        required = branch_required
        schema["properties"] = JSON::Any.new(properties) unless properties.empty?
        schema["required"] = JSON::Any.new(required.map { |name| JSON::Any.new(name) }) unless required.empty?
        schema["additionalProperties"] = @definition.additional_properties if @definition.additional_properties_set?
        Builders.merge_schema_keywords(schema, @definition)
      end

      def empty? : Bool
        to_schema.empty?
      end

      def required_fields : Array(String)
        branch_required
      end

      # A branch that only lists required properties becomes
      # dependentRequired rather than dependentSchemas, which is the smaller
      # thing to say when it is all that is meant.
      def validations_empty? : Bool
        to_schema.keys == ["required"]
      end

      private def branch_properties : Node
        @validations.merge(@definition.properties)
      end

      private def branch_required : Array(String)
        (@definition.required_properties + @required).uniq
      end
    end

    # What the block of `given` runs in: everything describes the then
    # branch, and `otherwise` the else branch.
    class ConditionalContext
      # :nodoc:
      getter then_builder : ConditionalBuilder

      def initialize(@then_builder : ConditionalBuilder, @else_builder : ConditionalBuilder)
      end

      def otherwise(&) : Nil
        with @else_builder yield @else_builder
      end

      def requires(*fields : String | Symbol) : Nil
        @then_builder.requires(fields)
      end

      def validates(field : String | Symbol, **options) : Nil
        @then_builder.validates(field, **options)
      end
    end

    # Everything else in a conditional is the ordinary schema DSL, evaluated
    # against the branch's definition (`method_missing` in the gem).
    #
    # :nodoc:
    macro delegate_dsl(target, prefix = "")
      {% for method in TYPE_METHODS %}
        def {{ prefix.id }}{{ method.id }}(*arguments, **options)
          {{ target }}.{{ method.id }}(*arguments, **options)
        end

        def {{ prefix.id }}{{ method.id }}(*arguments, **options, &)
          {{ target }}.{{ method.id }}(*arguments, **options) { |context| with context yield context }
        end
      {% end %}

      {% for method in %w[title description default examples deprecated read_only write_only id anchor comment
                         dynamic_anchor dynamic_ref vocabulary min_properties max_properties unevaluated_properties
                         unevaluated_items additional_properties self_schema raw reference] %}
        def {{ prefix.id }}{{ method.id }}(*arguments, **options)
          {{ target }}.{{ method.id }}(*arguments, **options)
        end
      {% end %}

      {% for method in %w[optional define keys_matching keys dependent given] %}
        def {{ prefix.id }}{{ method.id }}(*arguments, **options, &)
          {{ target }}.{{ method.id }}(*arguments, **options) { |context| with context yield context }
        end
      {% end %}
    end

    class ConditionalBuilder
      Schema.delegate_dsl @definition
    end

    class ConditionalContext
      Schema.delegate_dsl @then_builder.definition
    end

    # Checks that the definitions of a schema do not refer to each other in a
    # circle.
    class Validator
      private enum Mark
        White # unvisited
        Gray  # being processed
        Black # processed
      end

      def initialize(@definition : Definition)
      end

      def validate! : Nil
        definitions = @definition.definitions
        return if definitions.empty?

        marks = {} of String => Mark
        definitions.each_key do |node|
          visit(node, definitions, marks) if marks.fetch(node, Mark::White).white?
        end
      end

      def valid? : Bool
        validate!
        true
      rescue ValidationError
        false
      end

      private def visit(node : String, definitions : Node, marks : Hash(String, Mark)) : Nil
        mark = marks.fetch(node, Mark::White)
        return if mark.black?
        raise ValidationError.new("Circular reference detected involving '#{node}'") if mark.gray?

        marks[node] = Mark::Gray
        # A definition is any schema, not only an object with properties, so
        # the whole thing is searched for references.
        extract_references(definitions[node]?).each { |adjacent| visit(adjacent, definitions, marks) }
        marks[node] = Mark::Black
      end

      private def extract_references(property : JSON::Any?) : Array(String)
        references = [] of String
        if hash = property.try(&.as_h?)
          if reference = hash["$ref"]?.try(&.as_s?)
            reference.split("/").last?.try { |name| references << name }
          else
            hash.each_value { |value| references.concat(extract_references(value)) }
          end
        elsif array = property.try(&.as_a?)
          array.each { |item| references.concat(extract_references(item)) }
        end
        references
      end
    end

    # --- The class-level DSL ---------------------------------------------------

    @@definition = Definition.new

    macro inherited
      @@definition = ::CrystalLLM::Schema::Definition.new
    end

    # What this schema class declares.
    def self.definition : Definition
      @@definition
    end

    Schema.delegate_dsl definition, "self."

    # Sets the name the document is titled with, or returns it: the class
    # name unless one was set.
    def self.name(name : String | Symbol) : String
      definition.name(name)
    end

    # :ditto:
    def self.name : String
      definition.schema_name || super
    end

    def self.properties : Node
      definition.properties
    end

    def self.required_properties : Array(String)
      definition.required_properties
    end

    def self.definitions : Node
      definition.definitions
    end

    def self.annotations : Node
      definition.annotations
    end

    def self.core_keywords : Node
      definition.core_keywords
    end

    def self.object_keywords : Node
      definition.object_keywords
    end

    def self.conditions : Array(Node)
      definition.conditions
    end

    def self.dependencies : Hash(String, ConditionalBuilder)
      definition.dependencies
    end

    def self.validate! : Nil
      definition.validate!
    end

    def self.valid? : Bool
      definition.valid?
    end

    # Builds a schema from a block written in the DSL, for a shape that is
    # only known while the program runs (the gem's `Schema.create`, which
    # returns a class, and its `schema` helper).
    #
    #     schema = CrystalLLM::Schema.build("person") do
    #       string :name
    #       integer :age, required: false
    #     end
    #     schema.to_json_schema
    def self.build(name : String? = nil, *, description : String? = nil, &) : Schema
      definition = Definition.new
      with definition yield definition
      Schema.new(definition, name || definition.schema_name || "Schema", description)
    end

    # --- Instances (schematist's JsonOutput) -----------------------------------

    # What the schema declares.
    getter definition : Definition

    # The name the document is titled with.
    getter name : String

    # The description given to this instance, which wins over the class's.
    getter instance_description : String?

    def initialize(name : String? = nil, *, description : String? = nil)
      @definition = self.class.definition
      @name = name || self.class.name
      @instance_description = description
    end

    # :nodoc:
    protected def initialize(@definition : Definition, @name : String, @instance_description : String?)
    end

    def validate! : Nil
      @definition.validate!
    end

    def valid? : Bool
      @definition.valid?
    end

    # A Draft 2020-12 JSON Schema document, ready for any JSON Schema
    # validator.
    def to_json_schema : Node
      validate!

      document = Builders.schema_for(@definition)
      document["$defs"] = JSON::Any.new(@definition.definitions.dup) unless @definition.definitions.empty?

      class_description = document.delete("description")
      title = document.delete("title")
      header = Node{"$schema" => JSON::Any.new(DRAFT_2020_12), "title" => title || JSON::Any.new(@name)}
      if description = @instance_description
        header["description"] = JSON::Any.new(description)
      elsif class_description
        header["description"] = class_description
      end
      Values.resolve(header.merge(document), self)
    end

    def to_json(*_arguments) : String
      to_json_schema.to_pretty_json
    end

    def to_json(json : JSON::Builder) : Nil
      to_json_schema.to_json(json)
    end
  end
end
