# Crystal-only: typed structured output, which ruby_llm has no counterpart
# for. `Chat#with_schema` takes a type that includes `JSON::Serializable`
# and derives the JSON Schema from its instance variables, and
# `Chat#ask_as` asks and reads the answer back as that type.
#
#     struct Person
#       include JSON::Serializable
#       getter name : String
#       getter age : Int32?
#     end
#
#     person = chat.ask_as("Generate a person named Alice", Person)
#     person.name # => "Alice"
#
# Each instance variable is a property, named by its `@[JSON::Field(key:)]`
# when it has one. A nilable variable is optional, the others required.
# Arrays describe their items, and a nested type with instance variables
# its own object. A Hash, or a union of several types, is an unconstrained
# object: `from_json` does the authoritative typing.
module CrystalLLM
  class Chat
    # Sets the schema derived from the `JSON::Serializable` type *type* and
    # returns `self`. A class that is neither a `Schema` nor
    # `JSON::Serializable` is instantiated, as ruby_llm does, and its
    # instance gives the schema with `to_json_schema`.
    def with_schema(type : T.class) : self forall T
      {% if T < ::JSON::Serializable %}
        with_schema(Chat.typed_schema(T))
      {% else %}
        with_schema(type.new)
      {% end %}
    end

    # Asks *message* with the schema of *type* and returns the answer
    # deserialized as a *type*. Raises SchemaResponseError when the answer
    # has no text to read.
    def ask_as(message : String?, type : T.class, *, with attachments = nil) : T forall T
      response = with_schema(type).ask(message, with: attachments)
      content = response.content
      raise SchemaResponseError.new("ask_as(#{T}) got a response without content") if content.nil?

      T.from_json(content)
    end

    # The `{name, schema}` envelope `with_schema` takes for *type*.
    #
    # :nodoc:
    #
    # The walk over `T`'s instance variables is written out here: `T` names
    # the instantiated type only in this method's body, not in a macro it
    # is handed to. Nested types go through `json_fragment_for`, which is
    # given a concrete type.
    def self.typed_schema(type : T.class) : Hash(String, JSON::Any) forall T
      properties = {} of String => JSON::Any
      required = [] of JSON::Any
      {% for ivar in T.instance_vars %}
        {%
          ann = ivar.annotation(::JSON::Field)
          key = (ann && ann[:key]) ? ann[:key] : ivar.name.stringify
          single = ivar.type.union? ? ivar.type.union_types.reject(&.==(Nil)) : [ivar.type]
          single = single.size == 1 ? single[0] : nil
        %}
        {% if single == nil %}
          properties[{{ key }}] = JSON::Any.new({"type" => JSON::Any.new("object")} of String => JSON::Any)
        {% else %}
          properties[{{ key }}] = JSON::Any.new(::CrystalLLM::Chat.json_fragment_for({{ single }}))
        {% end %}
        {% unless ivar.type.nilable? %}
          required << JSON::Any.new({{ key }})
        {% end %}
      {% end %}

      schema = {
        "type"                 => JSON::Any.new("object"),
        "properties"           => JSON::Any.new(properties),
        "required"             => JSON::Any.new(required),
        "additionalProperties" => JSON::Any.new(false),
      } of String => JSON::Any
      {
        "name"   => JSON::Any.new(schema_name_for({{ T.name(generic_args: false).stringify }})),
        "schema" => JSON::Any.new(schema),
      }
    end

    # The schema name of a type: its last name segment, schema-name safe.
    #
    # :nodoc:
    def self.schema_name_for(name : String) : String
      bare = name.split("::").last
      sanitized = bare.gsub(/[^a-zA-Z0-9_-]/, "_")
      sanitized.empty? ? "response" : sanitized
    end

    # The object schema of a concrete type, from its instance variables.
    #
    # :nodoc:
    macro object_schema_fragment(type_node)
      begin
        %properties = {} of String => JSON::Any
        %required = [] of JSON::Any
        {% for ivar in type_node.resolve.instance_vars %}
          {%
            ann = ivar.annotation(::JSON::Field)
            key = (ann && ann[:key]) ? ann[:key] : ivar.name.stringify
            non_nil = ivar.type.union? ? ivar.type.union_types.reject(&.==(Nil)) : [ivar.type]
            single = non_nil.size == 1 ? non_nil[0] : nil
          %}
          {% if single == nil %}
            %properties[{{ key }}] = JSON::Any.new({"type" => JSON::Any.new("object")} of String => JSON::Any)
          {% else %}
            %properties[{{ key }}] = JSON::Any.new(::CrystalLLM::Chat.json_fragment_for({{ single }}))
          {% end %}
          {% unless ivar.type.nilable? %}
            %required << JSON::Any.new({{ key }})
          {% end %}
        {% end %}

        {
          "type"                 => JSON::Any.new("object"),
          "properties"           => JSON::Any.new(%properties),
          "required"             => JSON::Any.new(%required),
          "additionalProperties" => JSON::Any.new(false),
        } of String => JSON::Any
      end
    end

    # The schema of one (non-union) type.
    #
    # :nodoc:
    macro json_fragment_for(type_node)
      {% begin %}
        {% base = type_node.resolve %}
        {% if base <= String %}
          {"type" => JSON::Any.new("string")} of String => JSON::Any
        {% elsif base <= Bool %}
          {"type" => JSON::Any.new("boolean")} of String => JSON::Any
        {% elsif base <= Int %}
          {"type" => JSON::Any.new("integer")} of String => JSON::Any
        {% elsif base <= Float %}
          {"type" => JSON::Any.new("number")} of String => JSON::Any
        {% elsif base <= Array %}
          {
            "type"  => JSON::Any.new("array"),
            "items" => JSON::Any.new(::CrystalLLM::Chat.json_fragment_for({{ base.type_vars[0] }})),
          } of String => JSON::Any
        {% elsif !(base <= Hash) && base.instance_vars.size > 0 %}
          ::CrystalLLM::Chat.object_schema_fragment({{ base }})
        {% else %}
          {"type" => JSON::Any.new("object")} of String => JSON::Any
        {% end %}
      {% end %}
    end
  end
end
