# ported from lib/ruby_llm/tool.rb @ ruby_llm 2.3.0
require "json"
require "./schema"
require "./question"
require "./input_required_error"
require "./support/rescuable"

module CrystalLLM
  # :nodoc:
  class Parameter
    getter name : String
    getter type : String
    getter description : String?
    getter required : Bool

    # The JSON Schema of the parameter, when it was inferred from the Crystal
    # type of an `execute` argument. Crystal-only.
    getter schema : Hash(String, JSON::Any)?

    # Whether `type` was given, as opposed to left at its default.
    # Crystal-only.
    getter? typed : Bool

    def initialize(name : String | Symbol, *, type : String | Symbol | Nil = nil, @description : String? = nil,
                   @required : Bool = true, @schema : Hash(String, JSON::Any)? = nil)
      @name = name.to_s
      @typed = !type.nil?
      @type = (type || "string").to_s
    end

    def required? : Bool
      @required
    end
  end

  # A Tool is an action an AI model can call during a chat. Subclasses
  # describe themselves with `description`, declare their arguments, and
  # implement `execute`:
  #
  #     class Weather < CrystalLLM::Tool
  #       description "Gets current weather for a location"
  #
  #       def execute(latitude : Float64, longitude : Float64)
  #         response = HTTP::Client.get "https://api.open-meteo.com/v1/forecast?latitude=#{latitude}" \
  #                                     "&longitude=#{longitude}&current=temperature_2m,wind_speed_10m"
  #         JSON.parse(response.body)
  #       end
  #     end
  #
  #     chat.with_tools(Weather).ask "What's the weather in Berlin?"
  #
  # When no parameters are declared, the argument schema is inferred from
  # `execute`'s arguments: arguments without a default value become required
  # parameters and the others optional ones. Use `parameter` or `parameters`
  # when arguments need descriptions or structure.
  #
  # Divergences from ruby_llm, where Crystal differs from Ruby:
  #
  # - **The `execute` signature is read while compiling**, where ruby_llm asks
  #   `method(:execute).parameters` when the tool runs. Every argument of
  #   `execute` is one the model gives by name. A type restriction says how
  #   the JSON value the model sent is converted (`String`, any integer or
  #   float type, `Bool`, `Array(T)`, `Hash(String, T)`, an Enum, a nilable
  #   type, a union, `JSON::Any`, or a type with `from_json`), and gives the
  #   inferred parameter its JSON Schema type, where ruby_llm infers "string"
  #   for every keyword. An argument without a restriction receives the
  #   `JSON::Any` and is inferred as a string. A value that does not convert
  #   is answered with `{"error" => "Invalid tool arguments: ..."}`, like an
  #   unknown or a missing argument.
  # - **`**extra` cannot receive arguments named at run time.** Its
  #   counterpart is an argument restricted to `Tool::Rest`, which receives
  #   every argument `execute` does not name.
  # - **Results** are normalized into the `ToolResult` union by `Tool.result`:
  #   a String, an Attachment, a SearchResults, a mix of Strings and
  #   Attachments, or anything else as the `JSON::Any` it serializes to. A
  #   Hash such as `{error: "..."}` is a `JSON::Any` object with String keys.
  # - **`halt` raises** `Tool::HaltSignal` where ruby_llm throws: Crystal has
  #   no `throw`. `call` turns it into the `Tool::Halt` it returns, so a tool
  #   must not rescue `Exception` around `halt`.
  # - **`ask` returns one type per kind of question**: the text or the chosen
  #   value as a `String?`, `true` or nil for a page to visit, and the fields
  #   a block declares as a `Hash(String, JSON::Any)?`.
  # - Class-level declarations (`description`, `namespace`, `parameter`, ...)
  #   are copied to a subclass when it is defined, as in ruby_llm.
  # - **`resume` receives the arguments as a Hash** (`def resume(task :
  #   CrystalLLM::Task, arguments : Hash(String, JSON::Any))`), where ruby_llm
  #   passes keywords.
  # - A structured result is serialized by Crystal, which never escapes `&`,
  #   `<`, and `>` for HTML as Active Support's `to_json` does, so ruby_llm's
  #   step that turns those escapes back has no counterpart.
  class Tool
    include Support::Rescuable

    # The keyword of `execute` that receives the ToolCall being executed.
    #
    # :nodoc:
    TOOL_CALL_KEYWORD = "tool_call"

    # What the content of a tool result message is made from.
    alias Content = String | JSON::Any | Attachment | SearchResults | Array(Attachment | JSON::Any) | MCP::Result

    # A result that ends the turn, from `halt`.
    #
    # :nodoc:
    class Halt
      getter content : Content

      def initialize(@content : Content)
      end

      def_equals_and_hash content
    end

    # The first result of a background call, which says the call is going.
    #
    # :nodoc:
    class BackgroundResult
      getter content : Content

      def initialize(@content : Content)
      end

      def_equals_and_hash content
    end

    # How `halt` leaves `execute`: the Crystal form of ruby_llm's
    # `throw HALT`.
    #
    # :nodoc:
    class HaltSignal < Exception
      getter halt : Halt

      def initialize(@halt : Halt)
        super("A tool called halt outside a tool call")
      end
    end

    # Receives the arguments `execute` does not name: the counterpart of a
    # Ruby `**extra` keyword.
    #
    #     def execute(task : String, inputs : CrystalLLM::Tool::Rest)
    class Rest
      include Enumerable({String, JSON::Any})

      # The arguments by name.
      getter to_h : Hash(String, JSON::Any)

      def initialize(@to_h : Hash(String, JSON::Any) = {} of String => JSON::Any)
      end

      delegate :[], :[]?, :[]=, :has_key?, :keys, :values, :size, :empty?, :fetch, :dig, :dig?, :each_key,
        :each_value, to: @to_h

      def each(& : {String, JSON::Any} ->) : Nil
        @to_h.each { |entry| yield entry }
      end

      def to_json(json : JSON::Builder) : Nil
        @to_h.to_json(json)
      end

      def_equals_and_hash to_h
    end

    # The questions of a running call: the answers it was resumed with, how
    # many it has asked, and the tool a chat opened them for.
    #
    # :nodoc:
    class Asking
      property input : Hash(String, JSON::Any)?
      property asked : Int32 = 0
      property tool : Tool?

      def initialize(@input : Hash(String, JSON::Any)? = nil, @tool : Tool? = nil)
      end
    end

    # :nodoc:
    ASKING = Support::FiberLocal(Asking).new
    # :nodoc:
    RESUMING = Support::FiberLocal(Hash(String, JSON::Any)).new

    # What a tool class declares about itself. A subclass starts from a copy
    # of its parent's.
    #
    # :nodoc:
    class Declarations
      property description : String? = nil
      property namespace : String? = nil
      property namespace_description : String? = nil
      property parameters_schema_definition : SchemaDefinition? = nil
      property? requires_approval : Bool = false
      property approval_resolver : Proc(ToolCall, Bool?)? = nil
      property? deferred : Bool = false
      property? exclusive : Bool = false
      property? background : Bool = false
      property max_run_time : Int32 | Float64 | Nil = nil
      property inline_limit : Int32 | Bool | Nil = nil
      property timeout : Int32 | Float64 | Bool | Nil = nil
      property declared_parameters = {} of String => Parameter
      property provider_options = {} of String => JSON::Any

      def inherit : Declarations
        copy = dup
        copy.declared_parameters = declared_parameters.dup
        copy.provider_options = provider_options.dup
        copy
      end
    end

    @@declarations : Declarations? = nil
    @@tool_name : String? = nil

    # :nodoc:
    def self.declarations : Declarations
      @@declarations ||= Declarations.new
    end

    macro inherited
      @@declarations : ::CrystalLLM::Tool::Declarations? = nil
      @@tool_name : String? = nil

      # :nodoc:
      def self.declarations : ::CrystalLLM::Tool::Declarations
        @@declarations ||= {{ @type.superclass }}.declarations.inherit
      end

      # Copies the parent's declarations now, as ruby_llm's `inherited` does.
      declarations

      # :nodoc:
      def self.tool_name_memo : String?
        @@tool_name
      end

      # :nodoc:
      def self.tool_name_memo=(name : String?)
        @@tool_name = name
      end

      # A delegator answers with the signature of the tool it wraps.
      {% unless ([@type] + @type.ancestors).any? { |type| type.name == "CrystalLLM::Tool::Delegator" } %}
        ::CrystalLLM::Tool.define_execute_bridge
      {% end %}
    end

    # :nodoc:
    def self.tool_name_memo : String?
      @@tool_name
    end

    # :nodoc:
    def self.tool_name_memo=(name : String?)
      @@tool_name = name
    end

    # Defines the two methods that read `execute`'s signature. Their bodies
    # are macro code that runs when the methods are first called, once the
    # tool class is complete, and they are defined in every tool class so
    # that the default values of `execute`'s arguments are read where they
    # were written.
    #
    # :nodoc:
    macro define_execute_bridge
      # The arguments of the `execute` the tool class defines or inherits:
      # the last one defined by the nearest class that defines any.
      #
      # :nodoc:
      def execute_signature : ::CrystalLLM::Tool::Signature
        \{% begin %}
          \{% method = nil %}
          \{% for owner in [@type] + @type.ancestors %}
            \{% method = method || owner.methods.select { |candidate| candidate.name == "execute" }.last %}
          \{% end %}
          ::CrystalLLM::Tool::Signature.new(
            arguments: [
              \{% for argument in method.args %}
                \{% rest = argument.restriction.is_a?(Path) && argument.restriction.resolve? == ::CrystalLLM::Tool::Rest %}
                \{% unless argument.name == "tool_call" || rest %}
                  \{% if !argument.restriction.is_a?(Nop) %}
                    \{% type = argument.restriction %}
                  \{% elsif !argument.default_value.is_a?(Nop) %}
                    \{% type = "typeof(#{argument.default_value})".id %}
                  \{% else %}
                    \{% type = "::JSON::Any".id %}
                  \{% end %}
                  ::CrystalLLM::Tool::Signature::Argument.new(
                    name: \{{ argument.name.stringify }},
                    required: \{{ argument.default_value.is_a?(Nop) }},
                    schema: ::CrystalLLM::Tool::Signature.schema_for(\{{ type }}),
                  ),
                \{% end %}
              \{% end %}
            ] of ::CrystalLLM::Tool::Signature::Argument,
            accepts_tool_call: \{{ method.args.any? { |argument| argument.name == "tool_call" } }},
            accepts_extra: \{{ method.args.any? { |argument| argument.restriction.is_a?(Path) && argument.restriction.resolve? == ::CrystalLLM::Tool::Rest } }},
          )
        \{% end %}
      end

      # Converts the arguments the model gave into the ones `execute`
      # declares and calls it.
      #
      # :nodoc:
      def invoke_execute(__arguments : ::Hash(::String, ::JSON::Any),
                         __tool_call : ::CrystalLLM::ToolCall?) : ::CrystalLLM::ToolResult
        \{% begin %}
          \{% method = nil %}
          \{% for owner in [@type] + @type.ancestors %}
            \{% method = method || owner.methods.select { |candidate| candidate.name == "execute" }.last %}
          \{% end %}
          \{% if method.splat_index || !method.double_splat.is_a?(Nop) %}
            \{% raise "#{@type}#execute takes a splat, which cannot receive arguments named at run time: " \
                      "declare an argument restricted to CrystalLLM::Tool::Rest instead" %}
          \{% end %}
          \{% names = method.args.map(&.name.stringify) %}
          begin
            \{% for argument in method.args %}
              \{% rest = argument.restriction.is_a?(Path) && argument.restriction.resolve? == ::CrystalLLM::Tool::Rest %}
              \{% if argument.name == "tool_call" %}
                \{{ argument.internal_name }} = __tool_call
              \{% elsif rest %}
                \{{ argument.internal_name }} = ::CrystalLLM::Tool::Rest.new
                __arguments.each do |__name, __value|
                  \{{ argument.internal_name }}[__name] = __value unless \{{ names }}.includes?(__name)
                end
              \{% else %}
                \{% if !argument.restriction.is_a?(Nop) %}
                  \{% type = argument.restriction %}
                \{% elsif !argument.default_value.is_a?(Nop) %}
                  \{% type = "typeof(#{argument.default_value})".id %}
                \{% else %}
                  \{% type = "::JSON::Any".id %}
                \{% end %}
                \{{ argument.internal_name }} =
                  if __arguments.has_key?(\{{ argument.name.stringify }})
                    ::CrystalLLM::Tool::Signature.cast(__arguments[\{{ argument.name.stringify }}], \{{ type }},
                      \{{ argument.name.stringify }})
                  else
                    \{% if argument.default_value.is_a?(Nop) %}
                      raise ::CrystalLLM::Tool::Signature::InvalidArgument.new("missing keyword: \{{ argument.name }}")
                    \{% else %}
                      \{{ argument.default_value }}
                    \{% end %}
                  end
              \{% end %}
            \{% end %}
          rescue __invalid : ::CrystalLLM::Tool::Signature::InvalidArgument
            return ::CrystalLLM::Tool.result({"error" => "Invalid tool arguments: #{__invalid.message}"})
          end

          ::CrystalLLM::Tool.result(execute(
            \{% for argument in method.args %}
              \{{ argument.name }}: \{{ argument.internal_name }},
            \{% end %}
          ))
        \{% end %}
      end
    end

    define_execute_bridge

    # The arguments `execute` declares, as read while compiling.
    #
    # :nodoc:
    class Signature
      # Raised for an argument that does not convert to its declared type.
      class InvalidArgument < Exception; end

      record Argument, name : String, required : Bool, schema : Hash(String, JSON::Any)

      getter arguments : Array(Argument)
      getter? accepts_tool_call : Bool
      getter? accepts_extra : Bool

      def initialize(*, @arguments : Array(Argument), @accepts_tool_call : Bool, @accepts_extra : Bool)
      end

      def required_keywords : Array(String)
        @arguments.select(&.required).map(&.name)
      end

      def optional_keywords : Array(String)
        @arguments.reject(&.required).map(&.name)
      end

      # The JSON Schema of an argument of type *T*.
      def self.schema_for(type : T.class) : Hash(String, JSON::Any) forall T
        {% if T == JSON::Any %}
          {"type" => JSON::Any.new("string")}
        {% elsif T.union? %}
          {% members = T.union_types.reject { |member| member == Nil } %}
          {% if members.size == 1 %}
            schema_for({{ members[0] }})
          {% else %}
            {"anyOf" => JSON::Any.new([{% for member in members %} JSON::Any.new(schema_for({{ member }})), {% end %}])}
          {% end %}
        {% elsif T <= String || T <= Symbol || T <= Char %}
          {"type" => JSON::Any.new("string")}
        {% elsif T <= Int %}
          {"type" => JSON::Any.new("integer")}
        {% elsif T <= Number %}
          {"type" => JSON::Any.new("number")}
        {% elsif T == Bool %}
          {"type" => JSON::Any.new("boolean")}
        {% elsif T <= Array %}
          {"type" => JSON::Any.new("array"), "items" => JSON::Any.new(schema_for({{ T.type_vars[0] }}))}
        {% elsif T <= Enum %}
          {"type" => JSON::Any.new("string"),
           "enum" => JSON::Any.new(T.names.map { |name| JSON::Any.new(name.underscore) })}
        {% else %}
          {"type" => JSON::Any.new("object")}
        {% end %}
      end

      # Converts *value*, what the model gave for the argument *name*, to *T*.
      def self.cast(value : JSON::Any, type : T.class, name : String) : T forall T
        {% if T == JSON::Any %}
          value
        {% elsif T == Nil %}
          value.raw.nil? ? nil : invalid(name, "null")
        {% elsif T.union? %}
          {% members = T.union_types.reject { |member| member == Nil } %}
          {% if T.nilable? %}
            return nil if value.raw.nil?
          {% end %}
          {% if members.size == 1 %}
            cast(value, {{ members[0] }}, name)
          {% else %}
            {% for member in members %}
              begin
                return cast(value, {{ member }}, name)
              rescue InvalidArgument
              end
            {% end %}
            invalid(name, "one of #{ {{ members.map(&.stringify) }}.join(", ") }")
          {% end %}
        {% elsif T <= String %}
          value.as_s? || invalid(name, "a string")
        {% elsif T <= Int %}
          case raw = value.raw
          when Int64
            begin
              T.new(raw)
            rescue OverflowError
              invalid(name, "an integer that fits #{T}")
            end
          when Float64
            if raw.finite? && raw == raw.trunc && raw.abs < 9.0e18
              begin
                T.new(raw.to_i64)
              rescue OverflowError
                invalid(name, "an integer that fits #{T}")
              end
            else
              invalid(name, "an integer")
            end
          else
            invalid(name, "an integer")
          end
        {% elsif T <= Float %}
          case raw = value.raw
          when Int64, Float64 then T.new(raw)
          else                     invalid(name, "a number")
          end
        {% elsif T == Bool %}
          raw = value.raw
          raw.is_a?(Bool) ? raw : invalid(name, "true or false")
        {% elsif T <= Array %}
          items = value.as_a? || invalid(name, "an array")
          items.map_with_index { |item, index| cast(item, {{ T.type_vars[0] }}, "#{name}[#{index}]") }
        {% elsif T <= Hash %}
          entries = value.as_h? || invalid(name, "an object")
          result = {{ T }}.new
          entries.each { |key, item| result[key] = cast(item, {{ T.type_vars[1] }}, "#{name}.#{key}") }
          result
        {% elsif T <= Enum %}
          text = value.as_s? || invalid(name, "one of #{T.names.map(&.underscore).join(", ")}")
          T.parse?(text) || invalid(name, "one of #{T.names.map(&.underscore).join(", ")}")
        {% else %}
          begin
            T.from_json(value.to_json)
          rescue error : JSON::ParseException
            invalid(name, "a valid #{T} (#{error.message})")
          end
        {% end %}
      end

      private def self.invalid(name : String, expected : String) : NoReturn
        raise InvalidArgument.new("#{name} must be #{expected}")
      end
    end

    # Opens the questions of the call a chat makes of *tool*, with *input*,
    # the answers Chat saved for it, so the call and its `rescue_from` handler
    # ask in turn and each reads its answers when the call runs again.
    #
    # :nodoc:
    def self.asking(tool : Tool, input : Hash(String, JSON::Any)?, &)
      previous = ASKING.get
      ASKING.set(Asking.new(input, tool))
      begin
        yield
      ensure
        ASKING.set(previous)
      end
    end

    # Runs the block and returns its value, or the Halt a `halt` inside it
    # ended it with: the Crystal form of ruby_llm's `catch(Tool::HALT)`.
    #
    # :nodoc:
    def self.halting(&)
      yield
    rescue signal : HaltSignal
      signal.halt
    end

    # Returns the name the model calls this tool by, derived from the class
    # name: underscored, reduced to ASCII, with a trailing "_tool" removed.
    # Override this method to choose a different name.
    #
    #     WeatherLookup.tool_name # => "weather_lookup"
    def self.tool_name : String
      if memo = tool_name_memo
        return memo
      end

      normalized = name.unicode_normalize(:nfkd)
      ascii_name = normalized.gsub { |char| char.ascii? ? char : "" }.gsub(/[^a-zA-Z0-9_-]/, "-")
      self.tool_name_memo = Support::Utils.underscore(ascii_name).rchop("_tool")
    end

    # Sets the description the model sees for this tool, or returns the
    # current description when called without an argument.
    #
    #     class Weather < CrystalLLM::Tool
    #       description "Gets current weather for a location"
    #     end
    def self.description(text : String) : String
      declarations.description = text
    end

    # :ditto:
    def self.description : String?
      declarations.description
    end

    # Puts the tool in a namespace, or returns its namespace. Tools in
    # different namespaces can share a name. `description:` tells the model
    # what the namespace's tools are for, on APIs that describe namespaces.
    # Pass nil to remove an inherited namespace.
    #
    #     class CustomerLookup < CrystalLLM::Tool
    #       namespace "crm", description: "Customer records and orders"
    #     end
    #
    # A native client toolset, such as Anthropic's computer toolset, calls the
    # tools in its own namespace:
    #
    #     class Screenshot < CrystalLLM::Tool
    #       namespace "computer"
    #     end
    def self.namespace(value : String | Symbol | Nil, *, description : String? = nil) : String?
      declarations.namespace_description = description
      declarations.namespace = value.try(&.to_s)
    end

    # :ditto:
    def self.namespace : String?
      declarations.namespace
    end

    # :nodoc:
    def self.namespace_description : String?
      declarations.namespace_description
    end

    # Declares a parameter for the tool. Takes `type:` (the type of the
    # `execute` argument of the same name unless given, or "string"),
    # `description:`, and `required:` (defaults to true).
    #
    #     class Distance < CrystalLLM::Tool
    #       description "Calculates distance between two cities"
    #       parameter :origin, description: "Origin city name"
    #       parameter :destination, description: "Destination city name"
    #       parameter :units, type: :string, description: "metric or imperial", required: false
    #     end
    def self.parameter(name : String | Symbol, *, type : String | Symbol | Nil = nil, description : String? = nil,
                       required : Bool = true) : Parameter
      declared_parameters[name.to_s] = Parameter.new(name, type: type, description: description, required: required)
    end

    # :nodoc:
    def self.declared_parameters : Hash(String, Parameter)
      declarations.declared_parameters
    end

    # :nodoc:
    def self.parameters_schema_definition : SchemaDefinition?
      declarations.parameters_schema_definition
    end

    # Sets the JSON Schema for the tool's arguments. Accepts a schema Hash, a
    # `CrystalLLM::Schema` class or instance, or a block written in the
    # Schema DSL. Returns `self`.
    #
    #     class Scheduler < CrystalLLM::Tool
    #       description "Books a meeting"
    #
    #       parameters do
    #         object :window, description: "Time window to reserve" do
    #           string :start, description: "ISO8601 start time"
    #           string :finish, description: "ISO8601 end time"
    #         end
    #         array :participants, of: :string
    #       end
    #     end
    #
    # Raises ArgumentError when called without a schema or a block.
    def self.parameters(schema)
      if schema.nil?
        raise ArgumentError.new("parameters requires a schema or a block; declare single arguments with parameter")
      end

      declarations.parameters_schema_definition = SchemaDefinition.new(schema: schema)
      self
    end

    # :ditto:
    def self.parameters(&)
      declarations.parameters_schema_definition = SchemaDefinition.new { |fields| with fields yield fields }
      self
    end

    # :ditto:
    def self.parameters : NoReturn
      raise ArgumentError.new("parameters requires a schema or a block; declare single arguments with parameter")
    end

    # Declares that this tool must be approved before it executes. The
    # conversation loop pauses the tool call until a decision is recorded
    # with `Chat#approve` or `Chat#decline`, so `Chat#complete` returns
    # cleanly and can be called again once the decision exists.
    #
    #     class IssueRefund < CrystalLLM::Tool
    #       requires_approval
    #
    #       def execute(order_id : String)
    #         Refunds.issue!(order_id)
    #       end
    #     end
    #
    # Pass a block to resolve the decision yourself instead of using the
    # recorded one. The block receives the ToolCall and returns true to
    # execute, false to deny, or nil while the decision is pending.
    #
    # The block never runs at class definition. The loop consults it whenever
    # it needs the decision, which can be several times while the call is
    # pending, including after a crashed job resumes, so write it as an
    # idempotent read. If it also creates the approval request, make that a
    # find-or-create.
    #
    #     requires_approval { |tool_call| Approvals.status(tool_call.id) }
    def self.requires_approval : Nil
      declarations.requires_approval = true
      declarations.approval_resolver = nil
    end

    # :ditto:
    def self.requires_approval(&resolver : ToolCall -> Bool?) : Nil
      declarations.requires_approval = true
      declarations.approval_resolver = resolver
    end

    # :nodoc:
    def self.requires_approval? : Bool
      declarations.requires_approval?
    end

    # :nodoc:
    def self.approval_resolver : Proc(ToolCall, Bool?)?
      declarations.approval_resolver
    end

    # Declares that this tool runs by itself. When a chat runs a round of
    # tool calls concurrently (see `Chat#with_tool_options`), an exclusive
    # call waits for the calls before it to finish, and the calls after it
    # wait for it, while the other tools still run in parallel. Use it for
    # tools that share state, such as a browser page. When an exclusive call
    # waits for an approval or a Task, the calls after it stay pending until
    # it finishes.
    #
    #     class BrowserClick < CrystalLLM::Tool
    #       exclusive
    #     end
    def self.exclusive : Bool
      declarations.exclusive = true
    end

    # Returns whether this tool was declared with `exclusive`.
    def self.exclusive? : Bool
      declarations.exclusive?
    end

    # Declares that the model keeps working while a call to this tool runs.
    # When `execute` returns a Task, the chat tells the model the call is
    # running and goes on: the model can call other tools, answer the person,
    # or wait. Each later round resumes the call with `resume`, and the model
    # gets the result once it has one. On a provider that can't take a call's
    # result later, the call pauses the chat as any Task does. A model the
    # provider doesn't run async tools on rejects the request instead.
    #
    #     class RunTests < CrystalLLM::Tool
    #       background
    #       description "Runs the test suite"
    #
    #       def execute(tool_call : CrystalLLM::ToolCall? = nil)
    #         build = CI.start(key: tool_call.try(&.id))
    #         CrystalLLM::Task.new(status_message: "Build #{build.id} started", data: {"build_id" => build.id})
    #       end
    #
    #       def resume(task : CrystalLLM::Task, arguments : Hash(String, JSON::Any))
    #         build = CI.find(task.data["build_id"].as_s)
    #         build.finished? ? build.summary : task
    #       end
    #     end
    def self.background : Bool
      declarations.background = true
    end

    # Returns whether this tool was declared with `background`.
    def self.background? : Bool
      declarations.background?
    end

    # Seconds a run of this tool may take before a persisted chat treats it
    # as crashed, overriding `Configuration#max_run_time`.
    #
    # :nodoc:
    def self.max_run_time(seconds : Int | Float | Nil = nil) : Int32 | Float64 | Nil
      case seconds
      when Int   then declarations.max_run_time = seconds.to_i32
      when Float then declarations.max_run_time = seconds.to_f64
      end
      declarations.max_run_time
    end

    # Sets provider-specific metadata, such as Anthropic's `cache_control`
    # hints, merged verbatim into the tool payload sent to the provider.
    # Without an argument, returns the current options.
    #
    #     provider_options cache_control: {type: "ephemeral"}
    #
    # Raises ArgumentError if the options are nil.
    def self.provider_options(**options : **T) forall T
      {% if T.keys.empty? %}
        declarations.provider_options
      {% else %}
        declarations.provider_options = Support::JSONValue.object(**options)
        self
      {% end %}
    end

    # :ditto:
    def self.provider_options(options : Hash | NamedTuple)
      declarations.provider_options = Support::JSONValue.any(options).as_h
      self
    end

    # :ditto:
    def self.provider_options(options : Nil) : NoReturn
      raise ArgumentError.new("provider_options does not accept nil")
    end

    # Keeps this tool's definition out of the model's context until the
    # provider's tool search loads it. Pass `defer: false` to
    # `Chat#with_tools` to offer it up front in one chat. See
    # `Chat#deferred_tools`.
    #
    #     class DeepResearch < CrystalLLM::Tool
    #       description "Runs a multi-step web investigation"
    #       defer
    #     end
    def self.defer : Bool
      declarations.deferred = true
    end

    # :nodoc:
    def self.deferred? : Bool
      declarations.deferred?
    end

    # Declares that the model keeps working while a call to this tool runs.
    # When `execute` returns a Task, the chat tells the model the call is
    # running and goes on: the model can call other tools, answer the person,
    # or wait. Each later round resumes the call with `resume`, and the model
    # gets the result once it has one. On a provider that can't take a call's
    # result later, the call pauses the chat as any Task does. A model the
    # provider doesn't run async tools on rejects the request instead.
    #
    #     class RunTests < CrystalLLM::Tool
    #       background
    #       description "Runs the test suite"
    #
    #       def execute(tool_call : CrystalLLM::ToolCall)
    #         build = CI.start(key: tool_call.id)
    #         CrystalLLM::Task.new(status_message: "Build #{build.id} started", data: {"build_id" => build.id})
    #       end
    #
    #       def resume(task, arguments)
    #         build = CI.find(task.data["build_id"])
    #         build.finished? ? build.summary : task
    #       end
    #     end
    def self.background : Bool
      declarations.background = true
    end

    # Returns whether this tool was declared with `background`.
    def self.background? : Bool
      declarations.background?
    end

    # Sets how many characters this tool's results may have and still go to
    # the model whole. In a chat with a file store, a longer result is saved
    # as a file, and the model gets its start and the file's path. It
    # overrides the chat's own limit (see `Chat#with_file_store`). `false`
    # always sends results whole, for tools that already return what they
    # find in pages. Without an argument, returns the declared value, or nil.
    #
    #     class ExportOrders < CrystalLLM::Tool
    #       inline_limit 50_000
    #     end
    def self.inline_limit(characters : Int | Bool) : Int32 | Bool
      unless characters == false || (characters.is_a?(Int) && characters > 0)
        raise ArgumentError.new("inline_limit takes a positive number of characters or false")
      end

      declarations.inline_limit = characters.is_a?(Int) ? characters.to_i32 : false
    end

    # :ditto:
    def self.inline_limit : Int32 | Bool | Nil
      declarations.inline_limit
    end

    # Sets how many seconds a call to this tool may run when a chat runs it.
    # Past that, the call is stopped the way `Chat#cancel` stops one, and the
    # model gets an error result saying it timed out and may have partly run,
    # unless a `rescue_from` handler for ToolTimeoutError returns another. It
    # overrides the chat's own timeout (see `Chat#with_tool_options`); `false`
    # lets the tool run without one. Without an argument, returns the
    # declared value, or nil.
    #
    #     class Weather < CrystalLLM::Tool
    #       timeout 10
    #     end
    #
    # Divergence: Crystal cannot raise in a fiber that is running. A call
    # past its timeout stops where it next checks for a cancellation, as a
    # request, an MCP call, code in a sandbox, or a chat of its own does. One
    # that never checks is left to end by itself, and what it returns is
    # dropped.
    def self.timeout(seconds : Number | Bool) : Int32 | Float64 | Bool
      unless seconds == false || Tool.timeout?(seconds)
        raise ArgumentError.new("timeout takes a positive number of seconds or false")
      end

      declarations.timeout = Tool.seconds(seconds)
    end

    # :ditto:
    def self.timeout : Int32 | Float64 | Bool | Nil
      declarations.timeout
    end

    # :nodoc:
    def self.timeout?(seconds) : Bool
      case seconds
      when Float::Primitive then seconds.finite? && seconds > 0
      when Number           then seconds > 0
      else                       false
      end
    end

    # :nodoc:
    def self.seconds(value : Bool) : Bool
      value
    end

    # :ditto:
    def self.seconds(value : Int) : Int32
      value.to_i32
    end

    # :ditto:
    def self.seconds(value : Number) : Float64
      value.to_f64
    end

    # Normalizes what `execute` or a `rescue_from` handler returned into a
    # `ToolResult`: Strings, Attachments, SearchResults, MCP Results, Tasks,
    # and Halts stay as they are, an Array holding an Attachment keeps its
    # parts, and anything else becomes the `JSON::Any` it serializes to.
    def self.result(value : String | JSON::Any | Attachment | SearchResults | Halt | BackgroundResult | Task | MCP::Result) : ToolResult
      value
    end

    # :ditto:
    def self.result(value : Array | Tuple) : ToolResult
      parts = [] of Attachment | JSON::Any
      collect_parts(value, parts)
      parts.any?(Attachment) ? parts : json(value)
    end

    # :ditto:
    def self.result(value) : ToolResult
      json(value)
    end

    # :nodoc:
    def self.json(value : JSON::Any | String | Bool | Nil | Int | Float | Symbol) : JSON::Any
      Support::JSONValue.any(value)
    end

    # A time as ruby_llm's results carry it: ISO 8601 with milliseconds.
    #
    # :nodoc:
    def self.json(value : Time) : JSON::Any
      JSON::Any.new(value.to_rfc3339(fraction_digits: 3))
    end

    # :nodoc:
    def self.json(value : Array | Tuple) : JSON::Any
      list = [] of JSON::Any
      value.each { |item| list << json(item) }
      JSON::Any.new(list)
    end

    # :nodoc:
    def self.json(value : Rest) : JSON::Any
      JSON::Any.new(value.to_h)
    end

    # :nodoc:
    def self.json(value : Hash | NamedTuple) : JSON::Any
      hash = {} of String => JSON::Any
      value.each { |key, item| hash[key.to_s] = json(item) }
      JSON::Any.new(hash)
    end

    # :nodoc:
    def self.json(value : SearchResults | JSON::Serializable) : JSON::Any
      JSON.parse(value.to_json)
    end

    # :nodoc:
    def self.json(value) : JSON::Any
      JSON::Any.new(value.to_s)
    end

    private def self.collect_parts(value : Array | Tuple, parts : Array(Attachment | JSON::Any)) : Nil
      value.each { |item| collect_parts(item, parts) }
    end

    private def self.collect_parts(value : Attachment, parts : Array(Attachment | JSON::Any)) : Nil
      parts << value
    end

    private def self.collect_parts(value : Nil, parts : Array(Attachment | JSON::Any)) : Nil
    end

    private def self.collect_parts(value, parts : Array(Attachment | JSON::Any)) : Nil
      parts << json(value)
    end

    # Returns the text and the attachments of a tool result message for
    # *result*.
    #
    # :nodoc:
    def self.split_result(result : Attachment) : {String, Array(Attachment)}
      {"", [result]}
    end

    # :ditto:
    def self.split_result(result : Array(Attachment | JSON::Any)) : {String, Array(Attachment)}
      texts = [] of String
      attachments = [] of Attachment
      result.each do |part|
        case part
        when Attachment
          attachments << part
        else
          text = part.as_s?
          unless text
            raise ArgumentError.new(
              "Tool results mixing attachments can only contain Strings and CrystalLLM::Attachments")
          end
          texts << text
        end
      end
      {texts.join("\n\n"), attachments}
    end

    # :ditto:
    def self.split_result(result : String) : {String, Array(Attachment)}
      {result, [] of Attachment}
    end

    # :ditto:
    def self.split_result(result : JSON::Any) : {String, Array(Attachment)}
      content = case raw = result.raw
                when String      then raw
                when Hash, Array then result.to_json
                else                  raw.to_s
                end
      {content, [] of Attachment}
    end

    # :ditto:
    def self.split_result(result : SearchResults) : {String, Array(Attachment)}
      {result.to_json, [] of Attachment}
    end

    # :ditto:
    def self.split_result(result : Halt | BackgroundResult) : {String, Array(Attachment)}
      split_result(result.content)
    end

    # :ditto:
    def self.split_result(result : MCP::Result) : {String, Array(Attachment)}
      split_result(result.content)
    end

    # :ditto:
    def self.split_result(result : Task) : {String, Array(Attachment)}
      {result.to_s, [] of Attachment}
    end

    # :ditto:
    def self.split_result(result) : {String, Array(Attachment)}
      split_result(self.result(result))
    end

    @deferred : Bool = false
    @parameters_schema : Hash(String, JSON::Any)? = nil
    @parameters_schema_read : Bool = false

    # Returns the name the model calls this tool by, delegating to
    # `Tool.tool_name`. Override either one to choose a different name.
    #
    #     WeatherLookup.new.name # => "weather_lookup"
    def name : String
      self.class.tool_name
    end

    # Returns the tool's namespace, or nil when it has none. See
    # `Tool.namespace`.
    def namespace : String?
      self.class.namespace
    end

    # :nodoc:
    def namespace_description : String?
      self.class.namespace_description
    end

    # :nodoc:
    def qualified_name : String
      (namespace = self.namespace) ? "#{namespace}_#{name}" : name
    end

    # Returns the tool description declared on the class with
    # `Tool.description`.
    def description : String?
      self.class.description
    end

    # Returns whether *tool_call* must be approved before it runs: whether
    # this tool was declared with `Tool.requires_approval`. A subclass may
    # override it to decide from the call's arguments.
    def requires_approval?(tool_call : ToolCall? = nil) : Bool
      self.class.requires_approval?
    end

    # :nodoc:
    def approval_resolver : Proc(ToolCall, Bool?)?
      self.class.approval_resolver
    end

    # Returns whether every call to this tool runs without approval. A tool
    # that overrides `requires_approval?` may decide from a call's arguments,
    # so only a call can say.
    #
    # :nodoc:
    def approval_free? : Bool
      {% begin %}
        {% owner = ([@type] + @type.ancestors).find(&.methods.any? { |method| method.name == "requires_approval?" }) %}
        {{ owner.stringify == "CrystalLLM::Tool" || owner.stringify == "CrystalLLM::MCP::Tool" }} && !requires_approval?
      {% end %}
    end

    # Returns whether this tool runs by itself in a concurrent round of tool
    # calls: whether its class was declared with `Tool.exclusive`.
    def exclusive? : Bool
      self.class.exclusive?
    end

    # Returns whether the model keeps working while a call to this tool runs:
    # whether its class was declared with `Tool.background`.
    def background? : Bool
      self.class.background?
    end

    # Returns the limit declared on the class with `Tool.inline_limit`: a
    # number of characters, `false`, or nil to use the chat's.
    def inline_limit : Int32 | Bool | Nil
      self.class.inline_limit
    end

    # :nodoc:
    def max_run_time : Int32 | Float64 | Nil
      self.class.max_run_time
    end

    # Returns the timeout declared on the class with `Tool.timeout`: a number
    # of seconds, `false`, or nil to use the chat's.
    def timeout : Int32 | Float64 | Bool | Nil
      self.class.timeout
    end

    # :nodoc:
    def declared_parameters : Hash(String, Parameter)
      self.class.declared_parameters
    end

    # Returns the provider-specific tool metadata declared on the class.
    def provider_options : Hash(String, JSON::Any)
      self.class.provider_options
    end

    # Keeps this tool, and no other of its class, out of the model's context
    # until tool search loads it, as `Tool.defer` does for the class. Returns
    # `self`. `Chat#with_tools` and `Chat#with_mcp` take `defer:` to decide
    # for every tool they register instead.
    #
    #     chat.with_tools(CurrentTime.new, *connector_tools.map(&.defer))
    def defer : self
      @deferred = true
      self
    end

    # Returns whether this tool waits to be found by tool search: whether it
    # was deferred with `defer`, or its class with `Tool.defer`.
    def deferred? : Bool
      @deferred || self.class.deferred?
    end

    # Answers as the tool it wraps, forwarding the whole of a tool's surface
    # to it (ruby_llm: a SimpleDelegator).
    #
    # :nodoc:
    abstract class Delegator < Tool
      # The tool this one answers as.
      getter tool : Tool

      def initialize(@tool : Tool)
      end

      delegate :name, :namespace, :namespace_description, :qualified_name, :description, :approval_resolver,
        :exclusive?, :background?, :inline_limit, :max_run_time, :timeout, :declared_parameters, :provider_options, :deferred?,
        :parameters_schema, :execute_signature, to: @tool

      def requires_approval?(tool_call : ToolCall? = nil) : Bool
        @tool.requires_approval?(tool_call)
      end

      def approval_free? : Bool
        @tool.approval_free?
      end

      def defer : self
        @tool.defer
        self
      end

      def call(arguments : Hash(String, JSON::Any), *, tool_call : ToolCall? = nil) : ToolResult
        @tool.call(arguments, tool_call: tool_call)
      end

      def resume_call(state : Hash(String, JSON::Any), arguments : Hash(String, JSON::Any), *,
                      tool_call : ToolCall?) : ToolResult
        @tool.resume_call(state, arguments, tool_call: tool_call)
      end

      def rescues?(exception : Exception) : Bool
        @tool.rescues?(exception)
      end

      def rescue_with_handler(exception : Exception) : ToolResult
        @tool.rescue_with_handler(exception)
      end

      def resume(task : Task, arguments : Hash(String, JSON::Any))
        @tool.resume(task, arguments)
      end

      def task(state : Hash(String, JSON::Any), *, tool_call : ToolCall? = nil) : Task
        @tool.task(state, tool_call: tool_call)
      end

      def invoke_execute(__arguments : Hash(String, JSON::Any), __tool_call : ToolCall?) : ToolResult
        @tool.invoke_execute(__arguments, __tool_call)
      end
    end

    # A tool whose definition waits for the provider's tool search.
    #
    # :nodoc:
    class Deferred < Delegator
    end

    # A namespaced tool under its qualified name and without a namespace,
    # for a provider that has no namespaces.
    #
    # :nodoc:
    class Flattened < Delegator
      def self.wrap(tool : Tool) : Tool
        return Deferred.new(new(tool.tool)) if tool.is_a?(Deferred)

        new(tool)
      end

      def name : String
        @tool.qualified_name
      end

      def namespace : String?
        nil
      end

      def qualified_name : String
        name
      end
    end

    # Returns the JSON Schema for the tool's arguments, whether declared
    # explicitly or inferred from the `execute` signature.
    def parameters_schema : Hash(String, JSON::Any)?
      return @parameters_schema if @parameters_schema_read

      @parameters_schema_read = true
      definition = self.class.parameters_schema_definition
      @parameters_schema =
        if definition && definition.present?
          definition.json_schema
        elsif !declared_parameters.empty?
          SchemaDefinition.from_parameters(typed_declared_parameters).try(&.json_schema)
        else
          SchemaDefinition.from_parameters(inferred_parameters, allow_empty: true).try(&.json_schema)
        end
    end

    # Runs the tool with the arguments the model gave, validating them
    # against the `execute` signature before invoking it. CrystalLLM supplies
    # `tool_call:` when the call comes from a chat; pass it yourself only
    # when you need the ToolCall in a direct invocation.
    #
    #     Weather.new.call(latitude: 52.52, longitude: 13.405)
    def call(arguments : Hash(String, JSON::Any), *, tool_call : ToolCall? = nil) : ToolResult
      validation_error = validate_keyword_arguments(arguments)
      return Tool.result({"error" => "Invalid tool arguments: #{validation_error}"}) if validation_error

      CrystalLLM.logger.debug { "Tool #{name} called with: #{arguments.inspect}" }
      result = asking { halting { invoke_execute(arguments, tool_call) } }
      CrystalLLM.logger.debug { "Tool #{name} returned: #{result.inspect}" }
      result
    end

    # :ditto:
    def call(*, tool_call : ToolCall? = nil, **arguments) : ToolResult
      call(Support::JSONValue.object(**arguments), tool_call: tool_call)
    end

    # Asks the person who runs the chat *message* while `execute` runs, and
    # returns their answer. The call pauses until they answer (see
    # `Chat#pending_questions`), then `execute` runs again from the top, and
    # this time `ask` returns the answer:
    #
    #     def execute(destination : String)
    #       seat = ask("Window or aisle?", choices: %w[window aisle]) || return "No seat chosen."
    #       Flights.book!(destination, seat: seat)
    #     end
    #
    # Code before `ask` runs again too, so make it safe to repeat: ask first,
    # then act. A call may ask several questions, one after another, and each
    # run asks them in the same order. An answer reaches only the question it
    # was given to: when a run asks something else in its place, such as
    # after skipping a question or with other choices, the call pauses on the
    # new question, and the questions after it are asked again.
    #
    # Without options, `ask` takes free text and returns the String. With
    # `choices:` it returns the one the person picked, as a String: a choice
    # given as `17` comes back as `"17"`. With a block, it asks for the
    # fields the block declares, in the DSL of `Tool.parameters`, and returns
    # their values by name. With `url:`, it asks the person to visit a page,
    # such as to connect an account, and returns `true` once they say they
    # did.
    #
    # A Hash of `choices:` gives each value the title to show for it, and
    # `ask` returns the value. A value whose title is nil is shown as itself.
    #
    #     ask("Which card?", choices: {"17" => "River bank", "42" => "Money bank"}) # => "42"
    #
    #     passenger = ask("Who is flying?") do
    #       string :name, description: "As on the passport"
    #       integer :age, required: false
    #     end
    #     passenger # => {"name" => "Ada Lovelace", "age" => 36}
    #
    #     ask("Connect your calendar", url: authorization_url)
    #
    # Returns nil when the person declines. Outside a chat, nothing can pause
    # the call, so `ask` raises InputRequiredError. Raises ArgumentError when
    # given more than one of `choices:`, `url:`, and a block.
    def ask(message, *, choices = nil) : String?
      case answer = asked(message, false, choices: choices)
      when JSON::Any then answer.as_s? || answer.raw.to_s
      end
    end

    # :ditto:
    def ask(message, *, url : String) : Bool?
      asked(message, false, url: url) == true ? true : nil
    end

    # :ditto:
    def ask(message, *, choices, url) : String | Bool | Nil
      raise ArgumentError.new(ONE_KIND_OF_ANSWER) if choices && url

      url ? ask(message, url: url.to_s) : ask(message, choices: choices)
    end

    # :ditto:
    def ask(message, *, choices = nil, url = nil, &) : Hash(String, JSON::Any)?
      raise ArgumentError.new(ONE_KIND_OF_ANSWER) if choices || url

      schema = SchemaDefinition.new { |fields| with fields yield fields }.json_schema
      asked(message, true, schema: schema).as?(Hash(String, JSON::Any))
    end

    private ONE_KIND_OF_ANSWER = "ask takes choices:, url:, or a block of fields: one kind of answer at a time"

    private def asked(message, by_name : Bool, *, choices = nil, url : String? = nil,
                      schema : Hash(String, JSON::Any)? = nil)
      state = ASKING.get
      if state.nil?
        state = Asking.new
        ASKING.set(state)
      end
      index = state.asked
      state.asked += 1
      input = state.input || {} of String => JSON::Any
      requests = input["requests"]?.try(&.as_a?) || [] of JSON::Any
      question = Question.asked(index, message, choices: choices, url: url, schema: schema)
      if stored = answered_as(requests[index]?, question)
        return stored.asked_answer(by_name)
      end

      asked = requests.first(index).map { |data| Question.from_h(data.as_h) }
      raise InputRequiredError.new(name, asked + [question], input)
    end

    # Runs the tool with the arguments chosen by the model. Subclasses must
    # implement this method; the base implementation raises
    # NotImplementedError. The return value is sent back to the model. Return
    # a Hash like `{error: "..."}` to report a recoverable failure.
    #
    # Declare an optional `tool_call` argument to receive the ToolCall being
    # executed. The name is reserved: it never appears in the tool's argument
    # schema and is filled in by CrystalLLM, not by the model.
    #
    #     def execute(query : String, tool_call : CrystalLLM::ToolCall? = nil)
    #       AuditLog.create!(tool_call_id: tool_call.try(&.id))
    #       Search.run(query)
    #     end
    def execute
      raise NotImplementedError.new("Subclasses must implement #execute")
    end

    # Carries on a call that paused on *task*, the Task `execute` returned,
    # with the call's *arguments*. Each `Chat#complete` calls it once for
    # every paused call of the round. Return the call's result to finish it,
    # or a Task, *task* itself or a new one, to keep it paused. Tools that
    # return a Task must implement this method; the base implementation
    # raises NotImplementedError. If `resume` calls `ask`, the answer runs
    # `resume` again with the same task.
    #
    #     def resume(task : CrystalLLM::Task, arguments : Hash(String, JSON::Any))
    #       envelope = Signatures.find(task.data["envelope_id"].as_s)
    #       envelope.signed? ? "Signed on #{envelope.signed_on}" : task
    #     end
    def resume(task : Task, arguments : Hash(String, JSON::Any))
      raise NotImplementedError.new("#{self.class} returned a Task, so it must implement #resume")
    end

    # Returns the Task that *tool_call* paused on, from *state*, the Hash
    # `Task#to_h` returned. Override it to return a Task subclass.
    #
    #     def task(state : Hash(String, JSON::Any), *, tool_call : CrystalLLM::ToolCall? = nil) : CrystalLLM::Task
    #       SignatureTask.load(state, tool_call: tool_call)
    #     end
    def task(state : Hash(String, JSON::Any), *, tool_call : ToolCall? = nil) : Task
      Task.load(state, tool_call: tool_call)
    end

    # :nodoc:
    def resume_call(state : Hash(String, JSON::Any), arguments : Hash(String, JSON::Any), *,
                    tool_call : ToolCall?) : ToolResult
      return answered(state, arguments, tool_call: tool_call) unless state.has_key?("task")

      halting { Tool.result(resume(task(state, tool_call: tool_call), arguments)) }
    end

    # Ends the turn with *result* as this call's result: the model is not
    # asked to respond once the round's other calls finish. It stops
    # `execute` where it is called, so call it, or return it, when the tool
    # has said the last word, such as filing a ticket a triage turn exists
    # for. The result reaches the conversation as any other, and the next
    # `Chat#ask` starts a new turn. See `Chat#complete?`.
    #
    #     def execute(category : String)
    #       ticket.update!(category: category)
    #       halt "Filed as #{category}"
    #     end
    def halt(result = nil) : NoReturn
      content = Tool.result(result)
      content = content.content if content.is_a?(Halt | BackgroundResult)
      content = JSON::Any.new(content.to_s) if content.is_a?(Task)
      raise HaltSignal.new(Halt.new(content))
    end

    # Reports what the tool is doing while `execute` runs, so an application
    # can show it before the result arrives. `Chat#after_tool_progress`
    # callbacks receive it as a Progress. Pass `value:` and `total:` when you
    # can count the work. Outside a chat, the report goes nowhere.
    #
    #     def execute(url : String)
    #       progress "Downloading #{File.basename(url)}"
    #       pages = Scanner.pages(url)
    #       pages.map_with_index do |page, index|
    #         progress "Reading page #{index + 1} of #{pages.size}", value: index + 1, total: pages.size
    #         page.text
    #       end.join("\n")
    #     end
    def progress(message : String? = nil, *, value : Number? = nil, total : Number? = nil) : Nil
      Support::ProgressReporter.report(Progress.new(value: value, total: total, message: message))
      nil
    end

    # Runs the `rescue_from` handler matching *exception* and returns its
    # value as a tool result, or re-raises when no handler matches.
    def rescue_with_handler(exception : Exception) : ToolResult
      # Naming the type compiles this method for every tool class, each with
      # its own handlers.
      {% @type %}
      Tool.result(super)
    end

    # :nodoc:
    protected def validate_keyword_arguments(arguments : Hash(String, JSON::Any)) : String?
      signature = execute_signature
      required_keywords = signature.required_keywords

      argument_keys = arguments.keys
      missing_keyword = (required_keywords - argument_keys).first?
      return "missing keyword: #{missing_keyword}" if missing_keyword
      return nil if signature.accepts_extra?

      unknown_keyword = (argument_keys - (required_keywords + signature.optional_keywords)).first?
      return "unknown keyword: #{unknown_keyword}" if unknown_keyword

      nil
    end

    # :nodoc:
    protected def halting(&)
      Tool.halting { yield }
    end

    # A call's questions are counted from its start; one resumed keeps the
    # answers it was given (`answered`), and a call it makes of another tool
    # neither sees them nor moves its count. The call a chat makes of a tool
    # takes the questions `Tool.asking` opened for it, which its handler then
    # shares.
    #
    # :nodoc:
    protected def asking(&)
      previous = ASKING.get
      input = RESUMING.get
      RESUMING.set(nil)
      opened_for = previous.try(&.tool)
      previous.try(&.tool=(nil))
      ASKING.set(previous && opened_for.same?(self) ? previous : Asking.new(input))
      begin
        yield
      ensure
        ASKING.set(previous)
      end
    end

    # Runs a call again that paused on its questions (`ask`), now answered or
    # declined, with *input*, the state Chat saved for it.
    #
    # :nodoc:
    protected def answered(input : Hash(String, JSON::Any), arguments : Hash(String, JSON::Any), *,
                           tool_call : ToolCall?) : ToolResult
      RESUMING.set(input)
      begin
        call(arguments, tool_call: tool_call)
      ensure
        RESUMING.set(nil)
      end
    end

    # The question *data* stored, when it was answered and asks what
    # *question* asks.
    private def answered_as(data : JSON::Any?, question : Question) : Question?
      stored = data.try(&.as_h?).try { |hash| Question.from_h(hash) }
      stored if stored && stored.answered? && stored.asks?(question)
    end

    # :nodoc:
    protected def execute_accepts_tool_call? : Bool
      execute_signature.accepts_tool_call?
    end

    # :nodoc:
    protected def inferred_parameters : Hash(String, Parameter)
      parameters = {} of String => Parameter
      execute_signature.arguments.each do |argument|
        parameters[argument.name] = Parameter.new(argument.name, type: argument.schema["type"]?.try(&.as_s?),
          required: argument.required, schema: argument.schema)
      end
      parameters
    end

    # The declared parameters, each with the type of the `execute` argument
    # of its name unless it was declared with one.
    private def typed_declared_parameters : Hash(String, Parameter)
      inferred = inferred_parameters
      declared_parameters.transform_values do |parameter|
        argument = inferred[parameter.name]?
        next parameter if parameter.typed? || argument.nil?

        Parameter.new(parameter.name, type: argument.type, description: parameter.description,
          required: parameter.required, schema: argument.schema)
      end
    end

    # :nodoc:
    class SchemaDefinition
      def self.from_parameters(parameters : Hash(String, Parameter)?, *, allow_empty : Bool = false) : SchemaDefinition?
        return nil if parameters.nil? || (parameters.empty? && !allow_empty)

        properties = {} of String => JSON::Any
        parameters.each do |name, param|
          schema = param.schema.try(&.dup) || {"type" => JSON::Any.new(map_type(param.type))}
          if description = param.description
            schema["description"] = JSON::Any.new(description)
          end
          if schema["type"]?.try(&.as_s?) == "array" && !schema.has_key?("items")
            schema["items"] = JSON::Any.new(default_items_schema)
          end
          properties[name] = JSON::Any.new(schema)
        end

        required = parameters.select { |_, param| param.required }.keys

        new(schema: {
          "type"                 => JSON::Any.new("object"),
          "properties"           => JSON::Any.new(properties),
          "required"             => JSON::Any.new(required.map { |name| JSON::Any.new(name) }),
          "additionalProperties" => JSON::Any.new(false),
          "strict"               => JSON::Any.new(true),
        })
      end

      def self.map_type(type : String | Symbol) : String
        case type.to_s
        when "integer", "int"            then "integer"
        when "number", "float", "double" then "number"
        when "boolean"                   then "boolean"
        when "array"                     then "array"
        when "object"                    then "object"
        else
          "string"
        end
      end

      def self.default_items_schema : Hash(String, JSON::Any)
        {"type" => JSON::Any.new("string")}
      end

      @resolver : Proc(Hash(String, JSON::Any)?)?
      @json_schema : Hash(String, JSON::Any)? = nil

      def initialize(*, schema : Nil = nil)
        @resolver = nil
      end

      def initialize(*, schema : Hash | NamedTuple)
        @resolver = -> { Support::Utils.deep_dup(Support::JSONValue.any(schema)).as_h?.as(Hash(String, JSON::Any)?) }
      end

      def initialize(*, schema : Schema.class)
        @resolver = -> { SchemaDefinition.extract_schema(schema.new.to_json_schema) }
      end

      # Any object that describes itself with `to_json_schema`. Anything else
      # cannot be read as a schema.
      def initialize(*, schema)
        @resolver =
          if schema.responds_to?(:to_json_schema)
            -> { SchemaDefinition.extract_schema(Support::JSONValue.any(schema.to_json_schema).as_h?) }
          else
            -> { nil.as(Hash(String, JSON::Any)?) }
          end
      end

      # Builds the schema from a block written in the Schema DSL.
      def self.new(&) : SchemaDefinition
        new(schema: Schema.build { |fields| with fields yield fields })
      end

      def present? : Bool
        !@resolver.nil?
      end

      def json_schema : Hash(String, JSON::Any)?
        @json_schema ||= @resolver.try(&.call).try { |schema| Support::Utils.strip_schema_metadata(schema) }
      end

      # :nodoc:
      def self.extract_schema(schema_hash : Hash(String, JSON::Any)?) : Hash(String, JSON::Any)?
        return nil unless schema_hash

        schema = schema_hash["schema"]?.try(&.as_h?) || schema_hash
        Support::Utils.deep_dup(schema)
      end
    end
  end

  # What a tool call results in: what `Tool#execute` returned, normalized by
  # `Tool.result`, the `Tool::Halt` of a call that ended the turn, the
  # `Tool::BackgroundResult` of a call that goes on in the background, or the
  # Task of a call that finishes later.
  alias ToolResult = Tool::Content | Tool::Halt | Tool::BackgroundResult | Task

  # Crystal-only (no ruby_llm counterpart): a tool built from data known only
  # while the program runs, where Ruby would write `Class.new(Tool)`. The
  # schema is sent as it is given, and the block receives the arguments as
  # the model sent them, unvalidated.
  #
  #     tool = CrystalLLM::DynamicTool.new("search", "Searches the web",
  #       {type: "object", properties: {q: {type: "string"}}, required: ["q"]}) do |arguments|
  #       Search.run(arguments["q"].as_s)
  #     end
  class DynamicTool < Tool
    @dynamic_name : String
    @dynamic_description : String?
    @dynamic_schema : Hash(String, JSON::Any)?
    @body : Proc(Hash(String, JSON::Any), ToolResult)

    def initialize(name : String, description : String? = nil, parameters_schema = nil,
                   &body : Hash(String, JSON::Any) -> T) forall T
      @dynamic_name = name
      @dynamic_description = description
      @dynamic_schema = parameters_schema.try { |schema| Support::JSONValue.any(schema).as_h }
      @body = ->(arguments : Hash(String, JSON::Any)) { Tool.result(body.call(arguments)).as(ToolResult) }
    end

    def name : String
      @dynamic_name
    end

    def description : String?
      @dynamic_description
    end

    def parameters_schema : Hash(String, JSON::Any)?
      @dynamic_schema || super
    end

    def call(arguments : Hash(String, JSON::Any), *, tool_call : ToolCall? = nil) : ToolResult
      asking { halting { @body.call(arguments) } }
    end
  end
end
