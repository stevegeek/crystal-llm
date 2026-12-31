# Crystal-only: what an Agent class declares, and the values its
# declarations take. ruby_llm keeps them in the class's instance variables
# (`DUPED_INHERITED_CONFIG` and `COPIED_INHERITED_CONFIG` in agent.rb).
module CrystalLLM
  class Agent
    # A value ruby_llm evaluates for each chat with `instance_exec`: a
    # block, or a `-> { }` literal, that runs on the agent configuring the
    # chat.
    class Deferred(T)
      def initialize(&@block : Agent -> T)
      end

      # Runs the block on *agent*.
      def call(agent : Agent) : T
        @block.call(agent)
      end
    end

    # The model a `model` declaration names.
    alias ModelValue = String | Model | Nil

    # A chat option the `model` macro or a caller gives: the model, the
    # provider and protocol names, `assume_model_exists`, and the `context`.
    alias ChatOption = String | Bool | Model | Context | Deferred(ModelValue) | Nil

    # A `defer:` of `tools` or `mcp`: a value, or one decided for each chat.
    alias DeferValue = Bool | Deferred(Bool?) | Nil

    # A server `mcp` declares, as `Chat#with_mcp` takes it.
    alias MCPEntry = MCP | MCP.class | MCP::Definition

    # A value of `tool_options`.
    alias ToolOption = String | Int32 | Float64 | Bool | Tool | Tool.class | Nil

    # What `schema` holds once evaluated, as `Chat#with_schema` takes it.
    #
    # A Schema class is instantiated where it is declared (or where a block
    # returns it), so its own constructor is the one called: `Chat#with_schema`
    # instantiates the class it is given, which a value that may be any Schema
    # class cannot do.
    alias SchemaValue = Hash(String, JSON::Any) | Schema | Nil

    # The names `tool_options` takes.
    #
    # :nodoc:
    TOOL_OPTIONS = %w[choice calls concurrency workers rounds cost timeout]

    # A tool as an agent declares it: the Tool, Tool class, or Agent class
    # it was given, and how to get the Tool a chat registers. A class is
    # instantiated (or, an Agent class, converted with `to_tool`) for each
    # chat, as `Chat#with_tools` does.
    struct DeclaredTool
      # The Tool, Tool class, or Agent class declared.
      getter value : Tool | Tool.class | Agent.class

      def initialize(@value : Tool | Tool.class | Agent.class, @build : Proc(Tool))
      end

      # :nodoc:
      def build : Tool
        @build.call
      end

      def ==(other : DeclaredTool) : Bool
        value == other.value
      end
    end

    # An `instructions` declaration.
    record Instruction, value : String | Deferred(String?), append : Bool, persist : Bool,
      cache_until_here : Bool | Hash(String, JSON::Any)

    # A `file_store` declaration. A nil *store* is the chat's default
    # store, a new `FileStore::Memory`.
    record FileStoreDeclaration, store : Chat::FileReferences::StoreArgument | Deferred(Chat::FileReferences::StoreArgument?) | Nil,
      inline_limit : Int32 | Bool, tools : Array(String)

    # The `validate:` and `retries:` of a `schema` declaration. The validator
    # runs on the agent configuring the chat.
    record SchemaValidation, validator : Proc(Agent, Chat::OutputValidation::Validator)? = nil,
      retries : Int32? = nil do
      # Returns the declaration with the options *other* gives in place of
      # its own.
      def merge(other : SchemaValidation) : SchemaValidation
        SchemaValidation.new(other.validator || validator, other.retries || retries)
      end

      # :nodoc:
      def given? : Bool
        !(validator.nil? && retries.nil?)
      end
    end

    # What an Agent class declares. A subclass starts from a copy of its
    # parent's, made when the subclass is defined.
    #
    # :nodoc:
    class Declarations
      property chat_kwargs = {} of String => ChatOption
      property tools : Array(DeclaredTool) | Deferred(Array(DeclaredTool)) = [] of DeclaredTool
      property tools_defer : DeferValue = nil
      property mcp : Array(MCPEntry) | Deferred(Array(MCPEntry)) = [] of MCPEntry
      property mcp_defer : DeferValue = nil
      property provider_tools : Array(Tools::ProviderTools::Entry) | Deferred(Array(Tools::ProviderTools::Entry)) = [] of Tools::ProviderTools::Entry
      property tool_options : Hash(String, ToolOption) | Deferred(Hash(String, ToolOption)) = {} of String => ToolOption
      property instruction_declarations : Array(Instruction)? = nil
      property inherited_instruction_declarations : Array(Instruction)? = nil
      property temperature : Float64? = nil
      property max_output_tokens : Int64? = nil
      property thinking : Hash(String, JSON::Any) | Bool | Nil = nil
      property compaction : Hash(String, JSON::Any) | Bool | Nil = nil
      property context_budget : Chat::ContextBudget::Budget | Bool | Deferred(Chat::ContextBudget::Budget?) | Nil = nil
      property caching : Proc(Agent, Chat, Nil)? = nil
      property citations : Bool? = nil
      property code_execution : CodeExecution::Options | Bool | Proc(Agent, CodeExecution::Options | Bool) | Nil = nil
      property skills : Skill::Selection? = nil
      property file_store : FileStoreDeclaration | Bool | Nil = nil
      property end_user : String | Deferred(String?) | Nil = nil
      property owner : Accounting::Usage::Owner | Deferred(Accounting::Usage::Owner?) | Nil = nil
      property provider_options : Hash(String, JSON::Any) | Deferred(Hash(String, JSON::Any)?) = {} of String => JSON::Any
      property headers : Hash(String, String) | Deferred(Hash(String, String)?) = {} of String => String
      property schema : SchemaValue | Deferred(SchemaValue) = nil
      property schema_validation = SchemaValidation.new
      property fallbacks = [] of String | Model
      property fallback_options : NamedTuple(on: Array(Exception.class), drop_unsupported: Bool)? = nil
      property context : Context | Deferred(Context?) | Nil = nil
      property chat_class : ChatClass? = nil
      property input_names = [] of String
      property description : String? = nil
      property chat_callbacks = [] of Callback
      property around_join_callbacks = [] of Proc(QueuedMessage, Chat::Join, Nil)

      def inherit : Declarations
        copy = Declarations.new
        copy.inherited_instruction_declarations =
          (instruction_declarations || inherited_instruction_declarations).try(&.dup)
        copy.chat_kwargs = chat_kwargs.dup
        copy.tools = tools.is_a?(Array) ? tools.dup : tools
        copy.mcp = mcp.is_a?(Array) ? mcp.dup : mcp
        copy.provider_tools = provider_tools.is_a?(Array) ? provider_tools.dup : provider_tools
        copy.tool_options = tool_options.is_a?(Hash) ? tool_options.dup : tool_options
        copy.caching = caching
        copy.compaction = compaction
        copy.provider_options = provider_options.is_a?(Hash) ? provider_options.dup : provider_options
        copy.headers = headers.is_a?(Hash) ? headers.dup : headers
        copy.input_names = input_names.dup
        copy.fallbacks = fallbacks.dup
        copy.fallback_options = fallback_options
        copy.thinking = thinking
        copy.citations = citations
        copy.code_execution = code_execution
        copy.skills = skills
        copy.file_store = file_store
        copy.end_user = end_user
        copy.owner = owner
        copy.schema = schema
        copy.schema_validation = schema_validation
        copy.description = description
        copy.context = context
        copy.context_budget = context_budget
        copy.chat_class = chat_class
        copy.tools_defer = tools_defer
        copy.mcp_defer = mcp_defer
        copy.temperature = temperature
        copy.max_output_tokens = max_output_tokens
        copy.chat_callbacks = chat_callbacks.dup
        copy.around_join_callbacks = around_join_callbacks.dup
        copy
      end
    end

    # Normalizes what `tools` is given, or what its block returns.
    #
    # :nodoc:
    def self.declared_tools(value : Nil) : Array(DeclaredTool)
      [] of DeclaredTool
    end

    # :ditto:
    def self.declared_tools(values : Array) : Array(DeclaredTool)
      declared = [] of DeclaredTool
      values.each { |value| declared.concat(declared_tools(value)) }
      declared
    end

    # :ditto:
    #
    # Each element is normalized with its own type: iterating would merge
    # sibling Tool classes into the virtual `Tool.class`, which cannot be
    # instantiated without arguments.
    def self.declared_tools(values : Tuple(*T)) : Array(DeclaredTool) forall T
      declared = [] of DeclaredTool
      {% for index in 0...T.size %}
        declared.concat(declared_tools(values[{{ index }}]))
      {% end %}
      declared
    end

    # :ditto:
    def self.declared_tools(value : DeclaredTool) : Array(DeclaredTool)
      [value]
    end

    # :ditto:
    def self.declared_tools(tool : Tool) : Array(DeclaredTool)
      [DeclaredTool.new(tool, -> { tool.as(Tool) })]
    end

    # :ditto:
    def self.declared_tools(klass : T.class) : Array(DeclaredTool) forall T
      {% if T <= ::CrystalLLM::Agent %}
        [DeclaredTool.new(klass, -> { klass.to_tool.as(::CrystalLLM::Tool) })]
      {% elsif T <= ::CrystalLLM::Tool %}
        [DeclaredTool.new(klass, -> { klass.new.as(::CrystalLLM::Tool) })]
      {% else %}
        {% raise "tools takes Tool classes and instances, and Agent classes, got #{T}" %}
      {% end %}
    end

    # Normalizes what `mcp` is given, or what its block returns.
    #
    # :nodoc:
    def self.mcp_entries(value : Nil) : Array(MCPEntry)
      [] of MCPEntry
    end

    # :ditto:
    def self.mcp_entries(values : Array | Tuple) : Array(MCPEntry)
      entries = [] of MCPEntry
      values.each { |value| entries.concat(mcp_entries(value)) }
      entries
    end

    # :ditto:
    def self.mcp_entries(value : MCPEntry) : Array(MCPEntry)
      [value.as(MCPEntry)]
    end

    # Normalizes what `tool_options` is given, or what its block returns.
    # Raises ArgumentError for an option `Chat#with_tool_options` does not
    # take.
    #
    # :nodoc:
    def self.tool_option_hash(options : Nil) : Hash(String, ToolOption)
      {} of String => ToolOption
    end

    # :ditto:
    def self.tool_option_hash(options : Hash | NamedTuple) : Hash(String, ToolOption)
      hash = {} of String => ToolOption
      options.each do |name, value|
        unless TOOL_OPTIONS.includes?(name.to_s)
          raise ArgumentError.new("Unknown tool option: #{name}. with_tool_options takes #{TOOL_OPTIONS.join(", ")}")
        end

        hash[name.to_s] = tool_option(value)
      end
      hash
    end

    private def self.tool_option(value : Int) : ToolOption
      value.to_i32
    end

    private def self.tool_option(value : Float) : ToolOption
      value.to_f64
    end

    private def self.tool_option(value : Symbol) : ToolOption
      value.to_s
    end

    private def self.tool_option(value : String | Bool | Tool | Tool.class | Nil) : ToolOption
      value
    end

    # Applies *options* with `Chat#with_tool_options`, an option at a time
    # in the order that method applies them.
    #
    # :nodoc:
    def self.apply_tool_options(chat : Chat, options : Hash(String, ToolOption)) : Nil
      return if options.empty?

      if options.has_key?("choice")
        # One kind at a time: `Chat#with_tool_options` takes each, but not
        # a value that may be a tool or a tool class.
        case choice = options["choice"]
        when Nil                  then chat.with_tool_options(choice: nil)
        when String               then chat.with_tool_options(choice: choice)
        when Tool                 then chat.with_tool_options(choice: choice)
        when Int32, Float64, Bool then raise ArgumentError.new("tool_options choice: takes a mode or a tool, got #{choice.inspect}")
        else                           chat.with_tool_options(choice: choice)
        end
      end
      if options.has_key?("calls")
        calls = options["calls"]
        unless calls.is_a?(String | Int32 | Nil)
          raise ArgumentError.new("tool_options calls: takes :one, :many, or a number, got #{calls.inspect}")
        end
        chat.with_tool_options(calls: calls)
      end
      if options.has_key?("concurrency")
        concurrency = options["concurrency"]
        unless concurrency.is_a?(Bool | String | Nil)
          raise ArgumentError.new("tool_options concurrency: takes true or a mode, got #{concurrency.inspect}")
        end
        chat.with_tool_options(concurrency: concurrency)
      end
      {% for name in %w[workers rounds] %}
        if options.has_key?({{ name }})
          limit = options[{{ name }}]
          unless limit.is_a?(Int32 | Nil)
            raise ArgumentError.new("tool_options {{ name.id }}: takes a number, got #{limit.inspect}")
          end
          chat.with_tool_options({{ name.id }}: limit)
        end
      {% end %}
      {% for name in %w[cost timeout] %}
        if options.has_key?({{ name }})
          limit = options[{{ name }}]
          unless limit.is_a?(Int32 | Float64 | Nil)
            raise ArgumentError.new("tool_options {{ name.id }}: takes a number, got #{limit.inspect}")
          end
          chat.with_tool_options({{ name.id }}: limit)
        end
      {% end %}
    end

    # Normalizes what a `provider_tools` block returns: a list, or a Hash of
    # aliases and their options like the macro's keywords.
    #
    # :nodoc:
    def self.provider_tool_entries(value : Nil) : Array(Tools::ProviderTools::Entry)
      [] of Tools::ProviderTools::Entry
    end

    # :ditto:
    def self.provider_tool_entries(value : Hash | NamedTuple) : Array(Tools::ProviderTools::Entry)
      Tools::ProviderTools.normalize([] of String, value)
    end

    # :ditto:
    def self.provider_tool_entries(value : Array | Tuple) : Array(Tools::ProviderTools::Entry)
      Tools::ProviderTools.normalize(value)
    end

    # :ditto:
    def self.provider_tool_entries(value : Symbol | String) : Array(Tools::ProviderTools::Entry)
      Tools::ProviderTools.normalize({value})
    end

    # Normalizes provider options: a Hash or NamedTuple, or nil.
    #
    # :nodoc:
    def self.options_hash(value : Nil) : Hash(String, JSON::Any)?
      nil
    end

    # :ditto:
    def self.options_hash(value : Hash | NamedTuple) : Hash(String, JSON::Any)?
      Support::JSONValue.any(value).as_h
    end

    # Normalizes headers: a Hash or NamedTuple of names and values, or nil.
    #
    # :nodoc:
    def self.headers_hash(value : Nil) : Hash(String, String)?
      nil
    end

    # :ditto:
    def self.headers_hash(value : Hash | NamedTuple) : Hash(String, String)?
      headers = {} of String => String
      value.each { |name, header| headers[name.to_s] = header.to_s }
      headers
    end

    # Normalizes a schema: a Hash or NamedTuple JSON schema, a Schema class
    # or instance, or nil.
    #
    # :nodoc:
    def self.schema_value(value : Nil) : SchemaValue
      nil
    end

    # :ditto:
    def self.schema_value(value : Hash | NamedTuple) : SchemaValue
      Support::JSONValue.any(value).as_h
    end

    # :ditto:
    def self.schema_value(value : Schema) : SchemaValue
      value
    end

    # :ditto:
    def self.schema_value(value : T.class) : SchemaValue forall T
      {% if T <= ::CrystalLLM::Schema %}
        value.new
      {% else %}
        {% raise "schema takes a Schema class or instance, a JSON schema Hash, or nil, got #{T}" %}
      {% end %}
    end

    # Normalizes what a `model` block returns.
    #
    # :nodoc:
    def self.model_value(value : String | Model | Nil) : ModelValue
      value
    end

    # :ditto:
    def self.model_value(value : Symbol) : ModelValue
      value.to_s
    end

    # Applies what a `caching` block returns, as ruby_llm's
    # `apply_caching` does: nil leaves the chat alone, false disables
    # caching, and options enable it.
    #
    # :nodoc:
    def self.apply_caching_value(chat : Chat, value : Nil) : Nil
    end

    # :ditto:
    def self.apply_caching_value(chat : Chat, value : Bool) : Nil
      chat.with_caching(value)
      nil
    end

    # :ditto:
    def self.apply_caching_value(chat : Chat, value : Hash | NamedTuple) : Nil
      chat.with_caching(value)
      nil
    end

    # :ditto:
    def self.apply_caching_value(chat : Chat, value : CachedContent) : Nil
      chat.with_caching(value)
      nil
    end
  end
end
