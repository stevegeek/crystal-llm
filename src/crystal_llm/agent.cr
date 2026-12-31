# ported from lib/ruby_llm/agent.rb @ ruby_llm 2.3.0
require "./agent/declarations"

module CrystalLLM
  # An Agent is a reusable chat configuration defined as a class. Subclasses
  # declare a model, instructions, tools, and other settings once, then build
  # configured chats wherever they are needed.
  #
  #     class SupportAgent < CrystalLLM::Agent
  #       model "gpt-6-luna"
  #       instructions "You are a concise support assistant."
  #       tools SearchDocs, LookupAccount
  #     end
  #
  #     SupportAgent.new.ask "How do I reset my API key?"
  #
  # `Agent.chat` returns a configured Chat. When `Agent.chat_class` names a
  # persisted chat class, `Agent.create`, `Agent.create!`, and `Agent.find`
  # return configured records of that class instead.
  #
  # Configuration that depends on runtime state goes in blocks or `-> { }`
  # literals. Most blocks run after a chat is built, with `chat` and any
  # declared inputs available as methods. The `model` block runs before a
  # chat exists, and so does a deferred `context` block, which sees the
  # `record` that `Agent.create` is saving, or the one `Agent.find` found:
  #
  #     class WorkAssistant < CrystalLLM::Agent
  #       inputs workspace : Workspace
  #
  #       instructions { "You are helping #{workspace.name}" }
  #     end
  #
  #     WorkAssistant.chat(workspace: workspace)
  #
  # Agent instances delegate Chat's conversation API (`ask`, `complete`,
  # `with_tools`, and so on) to the wrapped chat, which is available via
  # `chat`. Read the conversation through `messages`.
  #
  # Divergences from ruby_llm, which builds the configuration with
  # `instance_exec`, `define_method`, and prepended modules at run time:
  #
  # - **Blocks become methods.** A declaration given a block, or a `-> { }`
  #   literal where it takes a value, turns it into an instance method of
  #   the agent class, and the chat runs it on an agent: the agent being
  #   built (`Agent.new`), or one bound to the chat without running
  #   `initialize` (`Agent.chat`, `Agent.find`), as ruby_llm binds one for
  #   its `rescue_from` handlers and callbacks. So `chat`, the inputs, and the
  #   agent's own methods are in reach, where ruby_llm's blocks see `chat`,
  #   `prompt`, and the inputs only. A Proc held in a variable and given as a
  #   value is called without the agent. Blocks are declared in the class
  #   body; called on the class from elsewhere, the declarations take values.
  # - **Inputs are typed** (`inputs workspace : Workspace`); an input
  #   declared by name alone (`inputs :tenant`) is a `JSON::Any`, converted
  #   from any JSON-compatible value (Symbols become Strings). Each is
  #   optional where an agent takes them, as in ruby_llm, and reading one
  #   that was not given raises ArgumentError (ruby_llm: NoMethodError). An
  #   input named like a method the agent already has keeps that method,
  #   as ruby_llm keeps delegated readers. A keyword that is neither an
  #   input nor a chat option (`model`, `provider`, `protocol`,
  #   `assume_model_exists`) does not compile.
  # - **Prompts are compile-time ECR templates** (see `Prompt`). `prompt
  #   "name"` inside a block, and the conventional `instructions` prompt, render
  #   `<agent_path>/<name>.txt.ecr` with `chat` and the agent's inputs as
  #   locals: the ones the template's text names, so an input the template
  #   never mentions need not be given.
  # - **`chat` is the Chat.** With a persisted record (see `chat_class`),
  #   `chat` is the record's `to_llm`, and `record` the record.
  # - **Errors ruby_llm raises when a class declares something wrong** are
  #   compile errors where the declaration shows them (a block where none
  #   is taken, a callback with both a method name and a block, an unknown
  #   option); values are checked when they are declared, as upstream.
  # - `create` applies the `context` declaration before the record is saved,
  #   as ruby_llm's does, when its class takes part (see `ChatRecord`); for
  #   any other class it applies the context once the record is created.
  # - Every Crystal class has a name, so ruby_llm's anonymous-agent cases
  #   (no conventional prompt, `to_tool` refused) do not arise.
  class Agent
    extend Chat::AgentRun::AgentClass
    include Chat::Rescuable::Rescuer
    include Support::DeprecatedEnumerable(Message)
    include Support::Rescuable

    # Simple value options: a class-level setter whose value the agent
    # forwards to the matching `Chat#with_*` when it builds its chat.
    #
    # :nodoc:
    PASSTHROUGH_OPTIONS = %w[temperature max_output_tokens]

    # :nodoc:
    THINKING_OPTIONS = %w[effort budget display]

    # The chat options an agent passes to `CrystalLLM.chat`: the `model`
    # macro's and a caller's. A caller may give a `context` too, which is
    # not listed, since an input may take that name.
    #
    # :nodoc:
    CHAT_OPTIONS = %w[model provider protocol assume_model_exists]

    # Counts the blocks agents declare, which become methods named apart.
    #
    # :nodoc:
    BLOCKS = [] of Nil

    # The inputs each `inputs` declaration of this class lists, as
    # `{name, type, typed}`.
    #
    # :nodoc:
    AGENT_INPUT_DECLARATIONS = [] of Nil

    # :nodoc:
    AGENT_INHERITED_INPUTS = [] of Nil

    @@declarations : Declarations? = nil

    # :nodoc:
    def self.declarations : Declarations
      @@declarations ||= Declarations.new
    end

    macro inherited
      @@declarations : ::CrystalLLM::Agent::Declarations? = nil

      # :nodoc:
      def self.declarations : ::CrystalLLM::Agent::Declarations
        @@declarations ||= {{ @type.superclass }}.declarations.inherit
      end

      # :nodoc:
      AGENT_INPUT_DECLARATIONS = [] of Nil

      {% declared = @type.superclass.constant("AGENT_INPUT_DECLARATIONS") %}
      # :nodoc:
      AGENT_INHERITED_INPUTS = {{ declared.empty? ? @type.superclass.constant("AGENT_INHERITED_INPUTS") : declared.last }}

      # Copies the parent's declarations now, as ruby_llm's `inherited` does.
      declarations
    end

    # Turns a block, or a `-> { }` literal given as *value*, into the method
    # `__agent_block_<number>` of the class whose body calls it. The
    # declaring macro counts the block in BLOCKS first, so that it knows
    # the number.
    #
    # :nodoc:
    macro __block_method(number, value, &block)
      # :nodoc:
      def __agent_block_{{ number }}
        {{ block ? block.body : value.body }}
      end
    end

    # Sets the model used by chats this agent builds. Extra options are
    # forwarded to `CrystalLLM.chat`: `provider:` to disambiguate the model,
    # `protocol:` to override its wire protocol, and `assume_model_exists:`.
    # A block picks the model when the chat is built, with the declared
    # inputs available as methods. Called with no arguments, returns the
    # configured chat options.
    #
    #     model "gpt-6-luna"
    #     model "gpt-6.1-sol", provider: :openai, protocol: :responses
    #     model { quality == "high" ? "gpt-6.1-sol" : "gpt-6-luna" }
    #
    # A `model:` passed to `Agent.chat`, `Agent.new`, `Agent.create`, or
    # `Agent.create!` replaces the declared model and its options, so the
    # caller's model resolves on its own provider unless the caller also
    # passes `provider:`. Options declared without a model stay.
    #
    # The block runs before the chat exists, so it can read inputs but not
    # `chat`.
    macro model(model_id = nil, **options, &block)
      {% if model_id.is_a?(NilLiteral) && options.empty? && !block %}
        {{ @type }}.chat_kwargs
      {% elsif block || model_id.is_a?(ProcLiteral) %}
        {% ::CrystalLLM::Agent::BLOCKS << nil %}{% number = ::CrystalLLM::Agent::BLOCKS.size %}
        __block_method({{ number }}, {{ model_id }}) {{ block }}
        {{ @type }}.__declare_model(
          ::CrystalLLM::Agent::Deferred(::CrystalLLM::Agent::ModelValue).new { |%agent| ::CrystalLLM::Agent.model_value(%agent.as({{ @type }}).__agent_block_{{ number }}) },
          {{ options.double_splat }})
      {% else %}
        {{ @type }}.__declare_model({{ model_id }}, {{ options.double_splat }})
      {% end %}
    end

    # Sets the model used by chats this agent builds, from values only.
    def self.model(model_id : String | Model | Nil = nil, **options) : Hash(String, ChatOption)
      return chat_kwargs if model_id.nil? && options.empty?

      __declare_model(model_id, **options)
    end

    # :nodoc:
    def self.__declare_model(model_value : String | Symbol | Model | Deferred(ModelValue) | Nil = nil,
                             **options : **T) : Hash(String, ChatOption) forall T
      kwargs = Agent.chat_options(options)
      kwargs["model"] = model_value.is_a?(Symbol) ? model_value.to_s : model_value unless model_value.nil?
      declarations.chat_kwargs = kwargs
    end

    # :nodoc:
    def self.chat_kwargs : Hash(String, ChatOption)
      declarations.chat_kwargs
    end

    # Converts chat options given as keywords into the Hash the agent keeps.
    # An option `CrystalLLM.chat` does not take does not compile.
    #
    # :nodoc:
    def self.chat_options(options : T) : Hash(String, ChatOption) forall T
      {% for key in T.keys %}
        {% unless CHAT_OPTIONS.includes?(key.stringify) || key.stringify == "context" %}
          {% raise "Unknown chat option: #{key}. An agent's chat takes #{CHAT_OPTIONS.join(", ").id}, context, or a declared input" %}
        {% end %}
      {% end %}
      kwargs = {} of String => ChatOption
      {% for key in T.keys %}
        kwargs[{{ key.stringify }}] = Agent.chat_option({{ key.stringify }}, options[{{ key.symbolize }}])
      {% end %}
      kwargs
    end

    # :nodoc:
    def self.chat_option(key : String, value : String | Model | Context | Bool | Nil) : ChatOption
      value
    end

    # :nodoc:
    def self.chat_option(key : String, value : Symbol) : ChatOption
      value.to_s
    end

    # Declares the tools for chats this agent builds. A block defers
    # construction until the chat is built. Configure how the model uses
    # them with `tool_options`. Called with no arguments, returns the
    # declared tools.
    #
    #     tools SearchDocs, LookupAccount
    #     tools { [TodoTool.new(chat: chat)] }
    #
    # Pass `defer:` as `Chat#with_tools` takes it, or a `-> { }` literal
    # that decides when the chat is built:
    #
    #     tools SearchDocs, LookupAccount, defer: true
    #     tools(defer: -> { many_tools? }) { connected_tools }
    #
    # With `defer:` alone it applies to the tools a parent agent declared.
    # An Agent class among the tools becomes its `to_tool`.
    macro tools(*tools, defer = nil, &block)
      {% if defer.is_a?(ProcLiteral) %}
        {% ::CrystalLLM::Agent::BLOCKS << nil %}{% number = ::CrystalLLM::Agent::BLOCKS.size %}
        {% defer_number = number %}
        __block_method({{ number }}, {{ defer }})
        {% defer = "::CrystalLLM::Agent::Deferred(::Bool?).new { |agent| agent.as(#{@type}).__agent_block_#{number}.as(::Bool?) }".id %}
      {% end %}
      {% if tools.empty? && !block %}
        {% if defer.is_a?(NilLiteral) %}
          {{ @type }}.declared_tools
        {% else %}
          {{ @type }}.__declare_tools_defer({{ defer }})
        {% end %}
      {% elsif block %}
        {% ::CrystalLLM::Agent::BLOCKS << nil %}{% number = ::CrystalLLM::Agent::BLOCKS.size %}
        __block_method({{ number }}, nil) {{ block }}
        {{ @type }}.__declare_tools(::CrystalLLM::Agent::Deferred(::Array(::CrystalLLM::Agent::DeclaredTool)).new { |%agent| ::CrystalLLM::Agent.declared_tools(%agent.as({{ @type }}).__agent_block_{{ number }}) }, {{ defer }})
      {% else %}
        {{ @type }}.__declare_tools(::CrystalLLM::Agent.declared_tools({ {{ tools.splat }} }), {{ defer }})
      {% end %}
    end

    # Declares the tools for chats this agent builds, from values only.
    def self.tools(*tools, defer : Bool? = nil) : Array(DeclaredTool) | Deferred(Array(DeclaredTool))
      if tools.empty?
        declarations.tools_defer = defer unless defer.nil?
        return declared_tools
      end

      __declare_tools(Agent.declared_tools(tools), defer)
    end

    # :nodoc:
    def self.declared_tools : Array(DeclaredTool) | Deferred(Array(DeclaredTool))
      declarations.tools
    end

    # :nodoc:
    def self.__declare_tools(tools : Array(DeclaredTool) | Deferred(Array(DeclaredTool)), defer : DeferValue) : Array(DeclaredTool) | Deferred(Array(DeclaredTool))
      declarations.tools_defer = defer
      declarations.tools = tools
    end

    # :nodoc:
    def self.__declare_tools_defer(defer : DeferValue) : Array(DeclaredTool) | Deferred(Array(DeclaredTool))
      declarations.tools_defer = defer unless defer.nil?
      declared_tools
    end

    # Connects MCP servers to chats this agent builds, applied via
    # `Chat#with_mcp`. A block defers construction until the chat is built,
    # with the declared inputs available. Called with no arguments, returns
    # the declared servers.
    #
    #     mcp Files
    #     mcp { [Linear.new(user: user), Files] }
    #
    # Pass `defer:` as `Chat#with_mcp` takes it, or a `-> { }` literal that
    # decides when the chat is built:
    #
    #     mcp GitHub, defer: true
    #
    # With `defer:` alone it applies to the servers a parent agent declared.
    macro mcp(*servers, defer = nil, &block)
      {% if defer.is_a?(ProcLiteral) %}
        {% ::CrystalLLM::Agent::BLOCKS << nil %}{% number = ::CrystalLLM::Agent::BLOCKS.size %}
        __block_method({{ number }}, {{ defer }})
        {% defer = "::CrystalLLM::Agent::Deferred(::Bool?).new { |agent| agent.as(#{@type}).__agent_block_#{number}.as(::Bool?) }".id %}
      {% end %}
      {% if servers.empty? && !block %}
        {% if defer.is_a?(NilLiteral) %}
          {{ @type }}.declared_mcp
        {% else %}
          {{ @type }}.__declare_mcp_defer({{ defer }})
        {% end %}
      {% elsif block %}
        {% ::CrystalLLM::Agent::BLOCKS << nil %}{% number = ::CrystalLLM::Agent::BLOCKS.size %}
        __block_method({{ number }}, nil) {{ block }}
        {{ @type }}.__declare_mcp(::CrystalLLM::Agent::Deferred(::Array(::CrystalLLM::Agent::MCPEntry)).new { |%agent| ::CrystalLLM::Agent.mcp_entries(%agent.as({{ @type }}).__agent_block_{{ number }}) }, {{ defer }})
      {% else %}
        {{ @type }}.__declare_mcp(::CrystalLLM::Agent.mcp_entries({ {{ servers.splat }} }), {{ defer }})
      {% end %}
    end

    # Connects MCP servers to chats this agent builds, from values only.
    def self.mcp(*servers, defer : Bool? = nil) : Array(MCPEntry) | Deferred(Array(MCPEntry))
      if servers.empty?
        declarations.mcp_defer = defer unless defer.nil?
        return declared_mcp
      end

      __declare_mcp(Agent.mcp_entries(servers), defer)
    end

    # :nodoc:
    def self.declared_mcp : Array(MCPEntry) | Deferred(Array(MCPEntry))
      declarations.mcp
    end

    # :nodoc:
    def self.mcp_defer : DeferValue
      declarations.mcp_defer
    end

    # :nodoc:
    def self.__declare_mcp(servers : Array(MCPEntry) | Deferred(Array(MCPEntry)), defer : DeferValue) : Array(MCPEntry) | Deferred(Array(MCPEntry))
      declarations.mcp_defer = defer
      declarations.mcp = servers
    end

    # :nodoc:
    def self.__declare_mcp_defer(defer : DeferValue) : Array(MCPEntry) | Deferred(Array(MCPEntry))
      declarations.mcp_defer = defer unless defer.nil?
      declared_mcp
    end

    # Sets how chats this agent builds use their tools, applied via
    # `Chat#with_tool_options`. Accepts `choice:`, `calls:`, `concurrency:`,
    # `workers:`, `rounds:`, `cost:`, and `timeout:`. A block defers
    # evaluation until the chat is built. Called with no arguments, returns
    # the configured options.
    #
    #     tool_options choice: :required, calls: :one
    #     tool_options rounds: 25, calls: 50
    #     tool_options rounds: 25, cost: 1.00
    #     tool_options timeout: 30
    macro tool_options(**options, &block)
      {% if options.empty? && !block %}
        {{ @type }}.declared_tool_options
      {% elsif block %}
        {% ::CrystalLLM::Agent::BLOCKS << nil %}{% number = ::CrystalLLM::Agent::BLOCKS.size %}
        __block_method({{ number }}, nil) {{ block }}
        {{ @type }}.__declare_tool_options(::CrystalLLM::Agent::Deferred(::Hash(::String, ::CrystalLLM::Agent::ToolOption)).new { |%agent| ::CrystalLLM::Agent.tool_option_hash(%agent.as({{ @type }}).__agent_block_{{ number }}) })
      {% else %}
        {{ @type }}.__declare_tool_options(::CrystalLLM::Agent.tool_option_hash({ {{ options.double_splat }} }))
      {% end %}
    end

    # Sets how chats this agent builds use their tools, from values only.
    def self.tool_options(**options) : Hash(String, ToolOption) | Deferred(Hash(String, ToolOption))
      return declared_tool_options if options.empty?

      __declare_tool_options(Agent.tool_option_hash(options))
    end

    # :nodoc:
    def self.declared_tool_options : Hash(String, ToolOption) | Deferred(Hash(String, ToolOption))
      declarations.tool_options
    end

    # :nodoc:
    def self.__declare_tool_options(options : Hash(String, ToolOption) | Deferred(Hash(String, ToolOption))) : Hash(String, ToolOption) | Deferred(Hash(String, ToolOption))
      declarations.tool_options = options
    end

    # Enables provider-executed tools for chats this agent builds, applied
    # via `Chat#with_provider_tools`. Accepts the same aliases, options, and
    # raw Hashes; a block defers evaluation until the chat is built and
    # returns a list, or a Hash of aliases and options like the keywords.
    # Called with no arguments, returns the declared entries.
    #
    #     provider_tools :web_search
    #     provider_tools web_search: {allowed_domains: ["crystal-lang.org"]}
    #     provider_tools { {web_search: {max_uses: max_searches}} }
    macro provider_tools(*tools, **tools_with_options, &block)
      {% if tools.empty? && tools_with_options.empty? && !block %}
        {{ @type }}.declared_provider_tools
      {% elsif block %}
        {% ::CrystalLLM::Agent::BLOCKS << nil %}{% number = ::CrystalLLM::Agent::BLOCKS.size %}
        __block_method({{ number }}, nil) {{ block }}
        {{ @type }}.__declare_provider_tools(::CrystalLLM::Agent::Deferred(::Array(::CrystalLLM::Tools::ProviderTools::Entry)).new { |%agent| ::CrystalLLM::Agent.provider_tool_entries(%agent.as({{ @type }}).__agent_block_{{ number }}) })
      {% else %}
        {{ @type }}.__declare_provider_tools(::CrystalLLM::Tools::ProviderTools.normalize({% if tools.empty? %}[] of ::String{% else %}{ {{ tools.splat }} }{% end %}{% unless tools_with_options.empty? %}, { {{ tools_with_options.double_splat }} }{% end %}))
      {% end %}
    end

    # Enables provider-executed tools for chats this agent builds, from
    # values only.
    def self.provider_tools(*tools, **tools_with_options) : Array(Tools::ProviderTools::Entry) | Deferred(Array(Tools::ProviderTools::Entry))
      return declared_provider_tools if tools.empty? && tools_with_options.empty?

      __declare_provider_tools(Tools::ProviderTools.normalize(tools, tools_with_options))
    end

    # :nodoc:
    def self.declared_provider_tools : Array(Tools::ProviderTools::Entry) | Deferred(Array(Tools::ProviderTools::Entry))
      declarations.provider_tools
    end

    # :nodoc:
    def self.__declare_provider_tools(tools : Array(Tools::ProviderTools::Entry) | Deferred(Array(Tools::ProviderTools::Entry))) : Array(Tools::ProviderTools::Entry) | Deferred(Array(Tools::ProviderTools::Entry))
      declarations.provider_tools = tools
    end

    # Adds system instructions for chats this agent builds. Accepts a String,
    # a block evaluated when the chat is built, or keyword locals for the
    # agent's conventional prompt template (for a WorkAssistant agent,
    # `app/prompts/work_assistant/instructions.txt.ecr`). Multiple
    # declarations are applied in order.
    #
    #     instructions "You are a helpful assistant."
    #     instructions { "You are helping #{workspace.name}" }
    #     instructions display_name: -> { chat_user.display_name }
    #     instructions append: true, persist: false do
    #       "Today is #{Time.local.to_s("%F")}"
    #     end
    #
    # The class's own declarations take precedence over its conventional
    # template. Inherited declarations are used only when neither exists.
    # With a persisted chat (see `chat_class`), declarations persist when the
    # record is created unless `persist: false`; `Agent.find` always
    # reapplies them without rewriting history. Called with no arguments,
    # returns the declarations.
    #
    # Divergence: a local's `-> { }` literal runs when the chat is built,
    # as in ruby_llm; the locals the conventional prompt receives besides
    # them are `chat` and the agent's inputs.
    macro instructions(text = nil, append = false, persist = true, cache_until_here = false, **prompt_locals, &block)
      {% if text.is_a?(NilLiteral) && prompt_locals.empty? && !block %}
        {{ @type }}.instruction_declarations
      {% elsif !block && !text.is_a?(ProcLiteral) && !text.is_a?(NilLiteral) %}
        {{ @type }}.__declare_instructions({{ text }}, append: {{ append }}, persist: {{ persist }}, cache_until_here: {{ cache_until_here }})
      {% else %}
        {% ::CrystalLLM::Agent::BLOCKS << nil %}{% number = ::CrystalLLM::Agent::BLOCKS.size %}
        {% if block || text.is_a?(ProcLiteral) %}
          __block_method({{ number }}, {{ text }}) {{ block }}
        {% else %}
          # :nodoc:
          def __agent_block_{{ number }}
            prompt("instructions",
              {% for key, value in prompt_locals %}
                {{ key }}: {% if value.is_a?(ProcLiteral) %}(begin
                  {{ value.body }}
                end){% else %}({{ value }}){% end %},
              {% end %})
          end
        {% end %}
        {{ @type }}.__declare_instructions(
          ::CrystalLLM::Agent::Deferred(::String?).new { |%agent| ::CrystalLLM::Agent.instruction_text(%agent.as({{ @type }}).__agent_block_{{ number }}) },
          append: {{ append }}, persist: {{ persist }}, cache_until_here: {{ cache_until_here }})
      {% end %}
    end

    # Adds system instructions for chats this agent builds, from values
    # only.
    def self.instructions(text : String? = nil, *, append : Bool = false, persist : Bool = true,
                          cache_until_here : Bool | NamedTuple | Hash(String, JSON::Any) = false) : Array(Instruction)
      return instruction_declarations if text.nil?

      __declare_instructions(text, append: append, persist: persist, cache_until_here: cache_until_here)
    end

    # :nodoc:
    def self.__declare_instructions(value : String | Deferred(String?), *, append : Bool, persist : Bool,
                                    cache_until_here : Bool | NamedTuple | Hash(String, JSON::Any)) : Array(Instruction)
      boundary = cache_until_here.is_a?(NamedTuple) ? Support::JSONValue.any(cache_until_here).as_h : cache_until_here
      own = declarations.instruction_declarations ||= [] of Instruction
      own << Instruction.new(value: value, append: append, persist: persist, cache_until_here: boundary)
      own
    end

    # :nodoc:
    def self.instruction_declarations : Array(Instruction)
      declarations.instruction_declarations || declarations.inherited_instruction_declarations || [] of Instruction
    end

    # :nodoc:
    def self.instruction_text(value : String?) : String?
      value
    end

    # Sets the sampling temperature for chats this agent builds. Called with
    # no argument, returns the configured value.
    #
    #     temperature 0.2
    def self.temperature(value : Number? = nil) : Float64?
      return declarations.temperature if value.nil?

      declarations.temperature = value.to_f64
    end

    # Caps the number of tokens chats this agent builds may generate.
    # Called with no argument, returns the configured value.
    #
    #     max_output_tokens 1000
    def self.max_output_tokens(value : Int? = nil) : Int64?
      return declarations.max_output_tokens if value.nil?

      declarations.max_output_tokens = value.to_i64
    end

    # Enables thinking for chats this agent builds, applied via
    # `Chat#with_thinking`. With no options, CrystalLLM chooses from the
    # model's registered controls. Accepts keywords or an options Hash. Pass
    # false to disable it. Passing nil raises ArgumentError.
    #
    #     thinking
    #     thinking false
    #     thinking effort: :low
    #     thinking budget: 10_000
    #     thinking display: :summarized
    def self.thinking(enabled : Bool | Nil = true, **options) : Hash(String, JSON::Any) | Bool
      declare_thinking(enabled, Support::JSONValue.object(**options))
    end

    # :ditto:
    def self.thinking(options : Hash | NamedTuple, **more) : Hash(String, JSON::Any) | Bool
      given = {} of String => JSON::Any
      options.each { |name, value| given[name.to_s] = Support::JSONValue.any(value) }
      declare_thinking(true, given.merge(Support::JSONValue.object(**more)))
    end

    private def self.declare_thinking(enabled : Bool?, options : Hash(String, JSON::Any)) : Hash(String, JSON::Any) | Bool
      raise ArgumentError.new("thinking accepts false or thinking options") if enabled.nil?
      raise ArgumentError.new("thinking false does not accept options") if !enabled && !options.empty?
      if options.values.any?(&.raw.nil?)
        raise ArgumentError.new("thinking options cannot be nil; use thinking false to disable")
      end

      unsupported = options.keys - THINKING_OPTIONS
      unless unsupported.empty?
        raise ArgumentError.new("thinking accepts #{THINKING_OPTIONS.join(", ")}, got #{unsupported.join(", ")}")
      end

      declarations.thinking = enabled ? options : false
    end

    # Enables context compaction for chats this agent builds, applied via
    # `Chat#with_compaction`. With no options, the provider's own defaults
    # apply. Pass false to disable it.
    #
    #     compaction
    #     compaction false
    #     compaction at: 50_000
    def self.compaction(options : Bool | Hash | NamedTuple | Nil = true, **more) : Hash(String, JSON::Any) | Bool
      value = case options
              when true       then Chat.compaction_options(more)
              when false      then more.empty? ? false : nil
              when Hash       then Chat.compaction_options(options).merge(Chat.compaction_options(more))
              when NamedTuple then Chat.compaction_options(options).merge(Chat.compaction_options(more))
              end
      raise ArgumentError.new("compaction accepts true, false, or compaction options") if value.nil?

      declarations.compaction = value
    end

    # Lets chats this agent builds run code in the configured sandbox,
    # applied via `Chat#with_code_execution`. Accepts the same options as
    # keywords or a Hash. Pass false to disable it. Passing nil raises
    # ArgumentError.
    #
    #     code_execution
    #     code_execution false
    #     code_execution languages: [:ruby, :python], gems: %w[prawn]
    #     code_execution sandbox: ReadOnlySandbox, escalate_to: [WorkspaceSandbox]
    #     code_execution mounts: -> { {"templates" => templates_dir} }
    #
    # A `mounts:` `-> { }` literal runs before each run, with `chat` and the
    # agent's inputs in scope, like the agent's other blocks.
    macro code_execution(enabled = true, **options, &block)
      {% raise "code_execution takes no block. Pass a -> { } literal as mounts: for each run" if block %}
      {% mounts = options[:mounts] %}
      {% if mounts.is_a?(ProcLiteral) %}
        {% ::CrystalLLM::Agent::BLOCKS << nil %}{% number = ::CrystalLLM::Agent::BLOCKS.size %}
        __block_method({{ number }}, {{ mounts }})
        {{ @type }}.__declare_code_execution(
          ::CrystalLLM::CodeExecution.options({{ enabled }}, {% for key, value in options %}{% unless key.stringify == "mounts" %}{{ key }}: {{ value }}, {% end %}{% end %} mounts: -> { {} of String => String }),
          ->(%agent : ::CrystalLLM::Agent) do
            ::CrystalLLM::CodeExecution.options({{ enabled }}, {% for key, value in options %}{% unless key.stringify == "mounts" %}{{ key }}: {{ value }}, {% end %}{% end %} mounts: -> { %agent.as({{ @type }}).__agent_block_{{ number }} })
          end)
      {% else %}
        {{ @type }}.__declare_code_execution(::CrystalLLM::CodeExecution.options({{ enabled }}, {{ options.double_splat }}), nil)
      {% end %}
    end

    # Lets chats this agent builds run code, from values only.
    def self.code_execution(enabled = true, **options) : Nil
      __declare_code_execution(CodeExecution.options(enabled, **options), nil)
    end

    # :nodoc:
    def self.__declare_code_execution(options : CodeExecution::Options | Bool,
                                      builder : Proc(Agent, CodeExecution::Options | Bool)?) : Nil
      declarations.code_execution = options == false ? false : (builder || options)
      nil
    end

    # Gives chats this agent builds the skills named, applied via
    # `Chat#with_skills` when the chat is built. Symbols name folders under
    # `Skill.roots`, Strings and `Path`s are paths to skill folders, `true`
    # is every skill under the roots, and `false` removes the skills a
    # parent agent declared. An agent without a `skills` declaration has no
    # skills. Called with no arguments, returns the declaration: the names,
    # true, false, or nil.
    #
    #     skills :invoices, :refunds
    #     skills true
    #     skills false
    def self.skills(*skills) : Skill::Selection?
      return declarations.skills if skills.empty?

      declarations.skills = Skill.selection(skills)
    end

    # Sets the safety identifier for chats this agent builds, applied via
    # `Chat#with_end_user`. A block defers evaluation until the chat is
    # built, so the id can come from the agent's inputs. Called with no
    # arguments, returns the configured value.
    #
    #     end_user "tenant-42"
    #     end_user { workspace.public_id }
    macro end_user(value = nil, &block)
      {% if value.is_a?(NilLiteral) && !block %}
        {{ @type }}.declared_end_user
      {% elsif block || value.is_a?(ProcLiteral) %}
        {% ::CrystalLLM::Agent::BLOCKS << nil %}{% number = ::CrystalLLM::Agent::BLOCKS.size %}
        __block_method({{ number }}, {{ value }}) {{ block }}
        {{ @type }}.__declare_end_user(::CrystalLLM::Agent::Deferred(::String?).new { |%agent| %agent.as({{ @type }}).__agent_block_{{ number }}.as(::String?) })
      {% else %}
        {{ @type }}.__declare_end_user({{ value }})
      {% end %}
    end

    # Sets the safety identifier for chats this agent builds, from a value
    # only.
    def self.end_user(value : String? = nil) : String | Deferred(String?) | Nil
      value.nil? ? declared_end_user : __declare_end_user(value)
    end

    # :nodoc:
    def self.declared_end_user : String | Deferred(String?) | Nil
      declarations.end_user
    end

    # :nodoc:
    def self.__declare_end_user(value : String | Deferred(String?)) : String | Deferred(String?) | Nil
      declarations.end_user = value
    end

    # Enables citations for chats this agent builds, applied via
    # `Chat#with_citations`. Pass false to disable them.
    #
    #     citations
    #     citations false
    def self.citations(value : Bool? = true) : Bool
      raise ArgumentError.new("citations accepts true or false") if value.nil?

      declarations.citations = value
    end

    # Enables prompt caching for chats this agent builds, applied via
    # `Chat#with_caching`. With no options, the provider's default behavior
    # applies. Pass false to stop CrystalLLM from sending cache controls. A
    # provider may still cache prompts implicitly. A block defers evaluation
    # until the chat is built. Accepts keywords or an options Hash.
    #
    #     caching
    #     caching false
    #     caching cache
    #     caching ttl: "1h"
    #     caching { {ttl: workspace.cache_ttl} }
    macro caching(enabled = true, **options, &block)
      {% if block %}
        {% raise "caching accepts options or a block, not both" unless options.empty? %}
        {% raise "caching false does not accept options or a block" if enabled.is_a?(BoolLiteral) && !enabled %}
        {% ::CrystalLLM::Agent::BLOCKS << nil %}{% number = ::CrystalLLM::Agent::BLOCKS.size %}
        __block_method({{ number }}, nil) {{ block }}
        {{ @type }}.__declare_caching(->(%agent : ::CrystalLLM::Agent, %chat : ::CrystalLLM::Chat) { ::CrystalLLM::Agent.apply_caching_value(%chat, %agent.as({{ @type }}).__agent_block_{{ number }}); nil })
      {% else %}
        {{ @type }}.__declare_caching_value({{ enabled }}, {{ options.double_splat }})
      {% end %}
    end

    # Enables prompt caching for chats this agent builds, from values only.
    def self.caching(enabled = true, **options) : Nil
      __declare_caching_value(enabled, **options)
    end

    # :nodoc:
    def self.__declare_caching_value(enabled : Bool | Nil = true, **options) : Nil
      raise ArgumentError.new("caching accepts false, a CachedContent, or caching options") if enabled.nil?
      raise ArgumentError.new("caching false does not accept options or a block") if !enabled && !options.empty?

      __declare_caching(->(_agent : Agent, chat : Chat) do
        enabled ? (options.empty? ? chat.with_caching : chat.with_caching(options)) : chat.with_caching(false)
        nil
      end)
    end

    # :nodoc:
    def self.__declare_caching_value(options : Hash | NamedTuple, **more) : Nil
      __declare_caching(->(_agent : Agent, chat : Chat) do
        # The chat converts each set of options; then they are merged.
        given = chat.with_caching(options).caching.as(Hash(String, JSON::Any))
        chat.with_caching(given.merge(chat.with_caching(more).caching.as(Hash(String, JSON::Any))))
        nil
      end)
    end

    # :nodoc:
    def self.__declare_caching_value(cache : CachedContent, **options) : Nil
      __declare_caching(->(_agent : Agent, chat : Chat) do
        options.empty? ? chat.with_caching(cache) : chat.with_caching({id: cache}.merge(options))
        nil
      end)
    end

    # :nodoc:
    def self.__declare_caching(applier : Proc(Agent, Chat, Nil)) : Nil
      declarations.caching = applier
      nil
    end

    # Sets options in the provider's request vocabulary for chats this agent
    # builds, applied via `Chat#with_provider_options`. A block defers
    # evaluation until the chat is built. Called with no arguments, returns
    # the configured value.
    #
    #     provider_options service_tier: "flex"
    macro provider_options(value = nil, **provider_options, &block)
      {% if value.is_a?(NilLiteral) && provider_options.empty? && !block %}
        {{ @type }}.declared_provider_options
      {% elsif block || value.is_a?(ProcLiteral) %}
        {% ::CrystalLLM::Agent::BLOCKS << nil %}{% number = ::CrystalLLM::Agent::BLOCKS.size %}
        __block_method({{ number }}, {{ value }}) {{ block }}
        {{ @type }}.__declare_provider_options(::CrystalLLM::Agent::Deferred(::Hash(::String, ::JSON::Any)?).new { |%agent| ::CrystalLLM::Agent.options_hash(%agent.as({{ @type }}).__agent_block_{{ number }}) })
      {% elsif provider_options.empty? %}
        {{ @type }}.__declare_provider_options(::CrystalLLM::Agent.options_hash({{ value }}).not_nil!)
      {% else %}
        {{ @type }}.__declare_provider_options(::CrystalLLM::Support::JSONValue.object({{ provider_options.double_splat }}))
      {% end %}
    end

    # Sets provider options for chats this agent builds, from values only.
    def self.provider_options(**provider_options) : Hash(String, JSON::Any) | Deferred(Hash(String, JSON::Any)?)
      return declared_provider_options if provider_options.empty?

      __declare_provider_options(Support::JSONValue.object(**provider_options))
    end

    # :nodoc:
    def self.declared_provider_options : Hash(String, JSON::Any) | Deferred(Hash(String, JSON::Any)?)
      declarations.provider_options
    end

    # :nodoc:
    def self.__declare_provider_options(value : Hash(String, JSON::Any) | Deferred(Hash(String, JSON::Any)?)) : Hash(String, JSON::Any) | Deferred(Hash(String, JSON::Any)?)
      declarations.provider_options = value
    end

    # Sets custom HTTP headers for chats this agent builds, applied via
    # `Chat#with_headers`. A block defers evaluation until the chat is
    # built. Called with no arguments, returns the configured value.
    #
    #     headers "X-Team": "billing"
    #     headers({"X-Team" => "billing"})
    macro headers(value = nil, **headers, &block)
      {% if value.is_a?(NilLiteral) && headers.empty? && !block %}
        {{ @type }}.declared_headers
      {% elsif block || value.is_a?(ProcLiteral) %}
        {% ::CrystalLLM::Agent::BLOCKS << nil %}{% number = ::CrystalLLM::Agent::BLOCKS.size %}
        __block_method({{ number }}, {{ value }}) {{ block }}
        {{ @type }}.__declare_headers(::CrystalLLM::Agent::Deferred(::Hash(::String, ::String)?).new { |%agent| ::CrystalLLM::Agent.headers_hash(%agent.as({{ @type }}).__agent_block_{{ number }}) })
      {% elsif headers.empty? %}
        {{ @type }}.__declare_headers(::CrystalLLM::Agent.headers_hash({{ value }}).not_nil!)
      {% else %}
        {{ @type }}.__declare_headers(::CrystalLLM::Agent.headers_hash({ {{ headers.double_splat }} }).not_nil!)
      {% end %}
    end

    # Sets custom HTTP headers for chats this agent builds, from values
    # only.
    def self.headers(**headers) : Hash(String, String) | Deferred(Hash(String, String)?)
      return declared_headers if headers.empty?

      __declare_headers(Agent.headers_hash(headers).not_nil!)
    end

    # :ditto:
    def self.headers(headers : Hash | NamedTuple) : Hash(String, String) | Deferred(Hash(String, String)?)
      __declare_headers(Agent.headers_hash(headers).not_nil!)
    end

    # :nodoc:
    def self.declared_headers : Hash(String, String) | Deferred(Hash(String, String)?)
      declarations.headers
    end

    # :nodoc:
    def self.__declare_headers(value : Hash(String, String) | Deferred(Hash(String, String)?)) : Hash(String, String) | Deferred(Hash(String, String)?)
      declarations.headers = value
    end

    # Sets the structured output schema for chats this agent builds, applied
    # via `Chat#with_schema`. Accepts a Schema class or instance, a JSON
    # schema Hash or its keywords, or a block. A plain block is built with the Schema DSL;
    # a `-> { }` literal is evaluated when the chat is built. Called with no
    # arguments, returns the configured value.
    #
    #     schema PersonSchema
    #     schema do
    #       string :verdict, enum: ["pass", "revise"]
    #       string :feedback
    #     end
    #     schema -> { strict ? StrictSchema : nil }
    #
    # Pass `validate:` and `retries:` to check each answer as
    # `Chat#with_schema` describes. A `-> { }` literal runs on the agent,
    # with access to its inputs, `chat`, and helper methods.
    #
    #     schema PersonSchema, retries: 2, validate: ->(person : JSON::Any) {
    #       "Age must be at least 18" if person["age"].as_i < 18
    #     }
    #
    # A class is checked through its own validations:
    #
    #     schema BookingSchema, validate: Booking, retries: 2
    #
    # Without a schema, the two apply to the one declared before.
    macro schema(value = nil, **options, &block)
      {% json_schema = options.keys.reject { |name| %w[validate retries].includes?(name.stringify) } %}
      {% unless json_schema.empty? %}
        {% unless value.is_a?(NilLiteral) && !block %}
          {% raise "schema takes one argument: a schema, a JSON Schema as keywords, or a block" %}
        {% end %}
        {% value = "{#{json_schema.map { |name| "#{name.stringify}: #{options[name]}".id }.splat}}".id %}
      {% end %}
      {% validate = options[:validate] || nil %}{% retries = options[:retries] || nil %}
      {% unless validate.is_a?(NilLiteral) && retries.is_a?(NilLiteral) && value.is_a?(NilLiteral) && !block %}
        {% if validate.is_a?(ProcLiteral) %}
          {% ::CrystalLLM::Agent::BLOCKS << nil %}{% validator_number = ::CrystalLLM::Agent::BLOCKS.size %}
          # :nodoc:
          def __agent_validator_{{ validator_number }}({{ validate.args.splat }})
            {{ validate.body }}
          end
        {% end %}
        {{ @type }}.__declare_schema_validation(
          {% if validate.is_a?(ProcLiteral) %}
            ->(%agent : ::CrystalLLM::Agent) do
              ::CrystalLLM::Chat::OutputValidation::Validator.new do |%output|
                ::CrystalLLM::Chat::OutputValidation.error_messages(
                  %agent.as({{ @type }}).__agent_validator_{{ validator_number }}({% unless validate.args.empty? %}%output{% end %}))
              end
            end,
          {% elsif validate.is_a?(NilLiteral) %}
            nil,
          {% else %}
            ::CrystalLLM::Agent.output_validator({{ validate }}),
          {% end %}
          {{ retries }}, replace: {{ !value.is_a?(NilLiteral) || !block.is_a?(Nop) }})
      {% end %}
      {% if value.is_a?(NilLiteral) && !block %}
        {{ @type }}.declared_schema
      {% elsif block %}
        {{ @type }}.__declare_schema(::CrystalLLM::Agent::Deferred(::CrystalLLM::Agent::SchemaValue).new { |_agent| ::CrystalLLM::Schema.build {{ block }}.as(::CrystalLLM::Agent::SchemaValue) })
      {% elsif value.is_a?(ProcLiteral) %}
        {% ::CrystalLLM::Agent::BLOCKS << nil %}{% number = ::CrystalLLM::Agent::BLOCKS.size %}
        __block_method({{ number }}, {{ value }})
        {{ @type }}.__declare_schema(::CrystalLLM::Agent::Deferred(::CrystalLLM::Agent::SchemaValue).new { |%agent| ::CrystalLLM::Agent.schema_value(%agent.as({{ @type }}).__agent_block_{{ number }}) })
      {% else %}
        {{ @type }}.__declare_schema(::CrystalLLM::Agent.schema_value({{ value }}))
      {% end %}
    end

    # Sets the structured output schema for chats this agent builds, from a
    # value only.
    def self.schema(value = nil, *, validate = nil, retries : Int? = nil) : SchemaValue | Deferred(SchemaValue)
      __declare_schema_validation(Agent.output_validator(validate), retries, replace: !value.nil?)
      value.nil? ? declared_schema : __declare_schema(Agent.schema_value(value))
    end

    # :ditto:
    def self.schema(*, validate = nil, retries : Int? = nil, **json_schema) : SchemaValue | Deferred(SchemaValue)
      return schema(nil, validate: validate, retries: retries) if json_schema.empty?

      schema(json_schema, validate: validate, retries: retries)
    end

    # :nodoc:
    def self.output_validator(validate) : Proc(Agent, Chat::OutputValidation::Validator)?
      validator = Chat::OutputValidation.validator(validate)
      return unless validator

      ->(_agent : Agent) { validator }
    end

    # :nodoc:
    def self.__declare_schema_validation(validator : Proc(Agent, Chat::OutputValidation::Validator)?, retries : Int?, *,
                                         replace : Bool) : Nil
      given = SchemaValidation.new(validator, retries.try(&.to_i32))
      declarations.schema_validation = replace ? given : declarations.schema_validation.merge(given)
    end

    # :nodoc:
    def self.declared_schema : SchemaValue | Deferred(SchemaValue)
      declarations.schema
    end

    # :nodoc:
    def self.__declare_schema(value : SchemaValue | Deferred(SchemaValue)) : SchemaValue | Deferred(SchemaValue)
      declarations.schema = value
    end

    # Sets fallback models for chats this agent builds, applied via
    # `Chat#with_fallbacks`. Called with no arguments, returns the
    # configured models. Keep the default `on:`: providers signal overload
    # as HTTP 529 or 503, and the default covers both.
    #
    #     fallbacks "gpt-4.1-mini", "claude-haiku-4-5"
    #     fallbacks "gpt-4.1-mini", on: CrystalLLM::Fallback::DEFAULT_ERRORS + [CrystalLLM::ContextLengthExceededError]
    #     fallbacks drop_unsupported: true
    def self.fallbacks(*models, on : Exception.class | Array(Exception.class) | Nil = nil,
                       drop_unsupported : Bool = false) : Array(String | Model)
      bare = models.empty? && !drop_unsupported
      return declarations.fallbacks if bare && on.nil?
      raise ArgumentError.new("To set fallback options, provide at least one fallback model") if bare

      list = [] of String | Model
      models.each { |model| Agent.collect_fallback_models(model, list) }
      errors = case on
               when Nil   then Fallback::DEFAULT_ERRORS
               when Array then on.map(&.as(Exception.class))
               else            [on] of Exception.class
               end
      declarations.fallback_options = {on: errors, drop_unsupported: drop_unsupported}
      declarations.fallbacks = list
    end

    # :nodoc:
    def self.fallback_options : NamedTuple(on: Array(Exception.class), drop_unsupported: Bool)?
      declarations.fallback_options
    end

    # :nodoc:
    def self.collect_fallback_models(model : String | Model, list : Array(String | Model)) : Nil
      list << model
    end

    # :nodoc:
    def self.collect_fallback_models(model : Symbol, list : Array(String | Model)) : Nil
      list << model.to_s
    end

    # :nodoc:
    def self.collect_fallback_models(models : Array | Tuple, list : Array(String | Model)) : Nil
      models.each { |model| collect_fallback_models(model, list) }
    end

    # :nodoc:
    def self.collect_fallback_models(model : Nil, list : Array(String | Model)) : Nil
    end

    # Sets a Context whose configuration chats this agent builds should use,
    # applied via `Chat#with_context`. A block taking a configuration
    # argument creates an isolated Context when the agent class is defined.
    # A block without arguments, or a `-> { }` literal, defers evaluation
    # until a chat is built or configured, with declared inputs available
    # as methods; `chat` is not built yet. `Agent.create` evaluates it once,
    # after the record passed its validation and before its model is
    # resolved, with `record` the record being saved. Called with no
    # argument or block, returns the configured context or deferred value.
    #
    #     context SharedContext
    #     context { |config| config.request_timeout = 180 }
    #     context -> { CrystalLLM.context { |config| config.openai_api_key = api_key } }
    macro context(value = nil, &block)
      {% if block && !value.is_a?(NilLiteral) %}
        {% raise "Pass a context or a block, not both" %}
      {% end %}
      {% if value.is_a?(ProcLiteral) && !value.args.empty? %}
        {% raise "context Proc must accept zero arguments" %}
      {% end %}
      {% if value.is_a?(NilLiteral) && !block %}
        {{ @type }}.declared_context
      {% elsif block && block.args.size > 0 %}
        {{ @type }}.__declare_context(::CrystalLLM.context {{ block }})
      {% elsif block || value.is_a?(ProcLiteral) %}
        {% ::CrystalLLM::Agent::BLOCKS << nil %}{% number = ::CrystalLLM::Agent::BLOCKS.size %}
        __block_method({{ number }}, {{ value }}) {{ block }}
        {{ @type }}.__declare_context(::CrystalLLM::Agent::Deferred(::CrystalLLM::Context?).new { |%agent| %agent.as({{ @type }}).__agent_block_{{ number }}.as(::CrystalLLM::Context?) })
      {% else %}
        {{ @type }}.__declare_context_value({{ value }})
      {% end %}
    end

    # Sets a Context whose configuration chats this agent builds use, from
    # a value only: a Context, or a Proc that takes no arguments and is
    # called for each chat.
    def self.context(value : Context | Proc | Nil = nil) : Context | Deferred(Context?) | Nil
      __declare_context_value(value)
    end

    # :nodoc:
    def self.__declare_context_value(value : Context | Nil) : Context | Deferred(Context?) | Nil
      value.nil? ? declared_context : __declare_context(value)
    end

    # :ditto:
    def self.__declare_context_value(value : Proc(T)) : Context | Deferred(Context?) | Nil forall T
      __declare_context(Deferred(Context?).new { |_agent| value.call.as(Context?) })
    end

    # A Proc that takes arguments.
    #
    # :ditto:
    def self.__declare_context_value(value : Proc) : Context | Deferred(Context?) | Nil
      raise ArgumentError.new("context Proc must accept zero arguments")
    end

    # :ditto:
    def self.context(& : Configuration ->) : Context | Deferred(Context?) | Nil
      __declare_context(CrystalLLM.context { |config| yield config })
    end

    # :nodoc:
    def self.declared_context : Context | Deferred(Context?) | Nil
      declarations.context
    end

    # :nodoc:
    def self.__declare_context(value : Context | Deferred(Context?)) : Context | Deferred(Context?) | Nil
      declarations.context = value
    end

    # Attaches a file store to chats this agent builds, with the tools to
    # work with it, applied via `Chat#with_file_store`, which takes the same
    # arguments. A `-> { }` literal given as the store runs once for each
    # chat, with `chat` and the agent's inputs in scope, like the agent's
    # other blocks. Pass nil to remove the store a parent agent declared.
    #
    #     file_store
    #     file_store inline_limit: 20_000, tools: :read
    #     file_store :memory
    #     file_store -> { "tmp/chats/#{chat_id}" }
    #     file_store nil
    #
    # Each chat gets a store of its own: without a store, a new
    # `FileStore::Memory`, or for a record that keeps its files itself (one
    # that answers `with_file_store` without a store, see `ChatRecord`),
    # the record's store. A folder path on its own is shared by every
    # chat, so use a `-> { }` literal to give each chat its own folder.
    macro file_store(store = :__agent_default, inline_limit = ::CrystalLLM::Chat::FileReferences::INLINE_LIMIT, tools = ::CrystalLLM::FileStore::Tools::DEFAULT, &block)
      {% raise "file_store takes no block. Pass the store as a -> { } literal instead" if block %}
      {% if store.is_a?(ProcLiteral) %}
        {% ::CrystalLLM::Agent::BLOCKS << nil %}{% number = ::CrystalLLM::Agent::BLOCKS.size %}
        __block_method({{ number }}, {{ store }})
        {{ @type }}.__declare_file_store(::CrystalLLM::Agent::Deferred(::CrystalLLM::Chat::FileReferences::StoreArgument?).new { |%agent| ::CrystalLLM::Agent.file_store_value(%agent.as({{ @type }}).__agent_block_{{ number }}) }, {{ inline_limit }}, {{ tools }})
      {% elsif store == :__agent_default %}
        {{ @type }}.__declare_file_store(nil, {{ inline_limit }}, {{ tools }})
      {% elsif store.is_a?(NilLiteral) %}
        {{ @type }}.__remove_file_store
      {% else %}
        {{ @type }}.__declare_file_store({{ store }}, {{ inline_limit }}, {{ tools }})
      {% end %}
    end

    # Attaches a file store to chats this agent builds, from values only.
    def self.file_store(store : Chat::FileReferences::StoreArgument | Nil = :memory, *,
                        inline_limit : Int | Bool = Chat::FileReferences::INLINE_LIMIT,
                        tools = FileStore::Tools::DEFAULT) : Nil
      return __remove_file_store if store.nil?

      __declare_file_store(store, inline_limit, tools)
    end

    # :nodoc:
    def self.__remove_file_store : Nil
      declarations.file_store = false
      nil
    end

    # :nodoc:
    def self.__declare_file_store(store : Chat::FileReferences::StoreArgument | Deferred(Chat::FileReferences::StoreArgument?) | Nil,
                                  inline_limit : Int | Bool, tools) : Nil
      Chat::FileReferences.validate(store.is_a?(Chat::FileReferences::StoreArgument) ? store : :memory,
        inline_limit: inline_limit, tools: tools)
      limit = inline_limit.is_a?(Int) ? inline_limit.to_i32 : inline_limit
      declarations.file_store = FileStoreDeclaration.new(store: store, inline_limit: limit,
        tools: FileStore::Tools.names(tools))
      nil
    end

    # :nodoc:
    def self.file_store_value(value : Chat::FileReferences::StoreArgument | Nil) : Chat::FileReferences::StoreArgument?
      value
    end

    # Sets the persisted chat class this agent creates and finds,
    # activating `Agent.create`, `Agent.create!`, `Agent.find`, and
    # `Agent.sync_instructions`. Accepts the class or its name as a String
    # (looked up when the program is compiled). Its records include
    # `Agent::ChatRecord`. Called with no argument, returns the configured
    # value.
    #
    #     chat_class ChatRecord
    macro chat_class(value = nil)
      {% if value.is_a?(NilLiteral) %}
        {{ @type }}.declared_chat_class
      {% elsif value.is_a?(StringLiteral) %}
        {{ @type }}.__declare_chat_class(::CrystalLLM::Agent::ChatClass.for({{ value }}, {{ value.id }}))
      {% else %}
        {{ @type }}.__declare_chat_class(::CrystalLLM::Agent::ChatClass.for({{ value }}.name, {{ value }}))
      {% end %}
    end

    # :nodoc:
    def self.declared_chat_class : ChatClass?
      declarations.chat_class
    end

    # :nodoc:
    def self.__declare_chat_class(value : ChatClass) : ChatClass
      declarations.chat_class = value
    end

    # Deprecated: use `chat_class`. CrystalLLM 3.0 removes it.
    macro chat_model(value = nil)
      ::CrystalLLM.deprecator.deprecate("Agent.chat_model", replacement: "Agent.chat_class", removal: "3.0")
      {{ @type }}.chat_class({{ value }})
    end

    # Creates a `chat_class` record, applies this agent's configuration to
    # it, and returns it. Keywords matching declared inputs become runtime
    # inputs; the rest (`model`, `provider`, `protocol`,
    # `assume_model_exists`, `context`) are forwarded to the class's
    # `create`. The record is saved with the model the agent's `context`
    # resolves, which comes before a `context:` given here.
    #
    #     chat = WorkAssistant.create(user: current_user)
    #
    # Raises ArgumentError if `chat_class` is not configured, or for a
    # `context:` its `create` does not take.
    def self.create(**kwargs) : ChatRecord
      with_chat_record(kwargs, bang: false).record
    end

    # Like `create`, but calls the class's `create!`, raising if the record
    # is invalid.
    def self.create!(**kwargs) : ChatRecord
      with_chat_record(kwargs, bang: true).record
    end

    private def self.with_chat_record(kwargs, *, bang : Bool) : RecordHandle
      chat_class = declarations.chat_class
      raise ArgumentError.new("chat_class must be configured to use create/create!") unless chat_class

      agent = allocate
      options = agent.__agent_take_inputs(kwargs)
      resolved_context = Unresolved.new.as(Context? | Unresolved)
      created = nil.as(RecordHandle?)
      begin
        record = chat_class.create(agent.resolved_chat_kwargs(options), bang: bang) do |handle|
          created = handle
          handle.defer_context { resolved_context = agent.__agent_creation_context(handle) }
        end
        if record.persisted?
          agent.__agent_bind(record)
          agent.apply_configuration(record, persist_instructions: true, resolved_context: resolved_context,
            chat_options: options)
        end
        record
      ensure
        created.try(&.discard_deferred_context)
      end
    end

    # Resolves the context of *record*, which is about to be saved, and
    # gives it to the record.
    #
    # :nodoc:
    def __agent_creation_context(record : RecordHandle) : Context?
      __agent_bind(record)
      value = resolved_context
      record.with_context(value) if value
      value
    end

    # Finds the `chat_class` record with *id* and applies this agent's
    # configuration at runtime, without persisting instructions. Returns
    # the record.
    #
    #     chat = WorkAssistant.find(params["id"])
    #
    # Raises ArgumentError if `chat_class` is not configured.
    def self.find(id : String | Int, **kwargs) : ChatRecord
      chat_class = declarations.chat_class
      raise ArgumentError.new("chat_class must be configured to use find") unless chat_class

      agent = allocate
      agent.__agent_take_inputs(kwargs)
      record = chat_class.find(id.is_a?(Int) ? id.to_i64 : id)
      agent.__agent_bind(record)
      agent.apply_configuration(record, persist_instructions: false)
      record.record
    end

    # Re-renders this agent's instructions and persists them on the given
    # `chat_class` record (or the record found by that id). Keywords
    # matching declared inputs become runtime inputs. Returns the record.
    #
    #     WorkAssistant.sync_instructions(chat)
    #
    # Raises ArgumentError if `chat_class` is not configured.
    def self.sync_instructions(chat_or_id : ChatRecord | String | Int, **kwargs) : ChatRecord
      chat_class = declarations.chat_class
      raise ArgumentError.new("chat_class must be configured to use sync_instructions") unless chat_class

      agent = allocate
      agent.__agent_take_inputs(kwargs)
      record = case chat_or_id
               when ChatRecord
                 handle = RecordHandle.for(chat_or_id)
                 chat_class.matches?(handle) ? handle : raise ArgumentError.new("#{chat_or_id.class} is not a #{chat_class.declared}")
               when Int then chat_class.find(chat_or_id.to_i64)
               else          chat_class.find(chat_or_id)
               end
      agent.__agent_bind(record)
      agent.__agent_sync_instructions(record)
      record.record
    end

    # :nodoc:
    def __agent_sync_instructions(record : RecordHandle) : Nil
      apply_chat_options(record, {} of String => ChatOption)
      apply_context(record, Unresolved.new)
      apply_instructions(record, persist: true, persistent_only: true)
    end

    private def rails_chat_record?(target : Chat | RecordHandle) : Bool
      chat_class = self.class.declarations.chat_class
      !chat_class.nil? && target.is_a?(RecordHandle) && chat_class.matches?(target)
    end

    # Declares named runtime inputs. Matching keyword arguments passed to
    # `Agent.chat`, `Agent.create`, `Agent.create!`, `Agent.find`,
    # `Agent.new`, or `Agent.to_tool` become methods inside the agent's
    # blocks, its callbacks, and its `rescue_from` handlers. Called with no
    # arguments, returns the declared names. A subclass that declares
    # inputs replaces its parent's.
    #
    #     inputs workspace : Workspace, user : User?
    #     inputs :tenant # a JSON::Any input
    macro inputs(*names)
      {% if names.empty? %}
        {{ @type }}.input_names
      {% else %}
        {% entries = names.map { |name| name.is_a?(TypeDeclaration) ? {name.var.id.stringify, name.type, true} : {name.id.stringify, "::JSON::Any".id, false} } %}
        {% AGENT_INPUT_DECLARATIONS << entries.map { |entry| {entry[0], entry[2]} } %}
        {% for entry in entries %}
          {% if %w[chat inputs persist_instructions].includes?(entry[0]) || ::CrystalLLM::Agent::CHAT_OPTIONS.includes?(entry[0]) %}
            {% raise "An agent input cannot be named #{entry[0].id}: #{@type} takes it as a keyword of its own" %}
          {% end %}
          # :nodoc:
          @__agent_input_{{ entry[0].id }} : ::Union({{ entry[1] }}, ::Nil) = nil

          # :nodoc:
          def __agent_input_value_{{ entry[0].id }} : {{ entry[1] }}
            __agent_require_input({{ entry[0] }})
            @__agent_input_{{ entry[0].id }}.as({{ entry[1] }})
          end

          {% unless ([@type] + @type.ancestors).any? { |type| type.has_method?(entry[0]) } %}
            # Returns the runtime input `{{ entry[0].id }}`.
            def {{ entry[0].id }} : {{ entry[1] }}
              __agent_input_value_{{ entry[0].id }}
            end
          {% end %}
        {% end %}

        # :nodoc:
        def __agent_assign_json_inputs(values : ::Hash(::String, ::JSON::Any)) : ::Nil
          values.each do |name, value|
            case name
            {% for entry in entries %}
              when {{ entry[0] }}
                @__agent_input_{{ entry[0].id }} = {% if entry[2] %}::CrystalLLM::Agent.cast_input(value, {{ entry[1] }}, {{ entry[0] }}){% else %}value{% end %}
            {% end %}
            else
              next
            end
            @__agent_given_inputs << name unless @__agent_given_inputs.includes?(name)
          end
        end

        # :nodoc:
        def __agent_input_schemas : ::Hash(::String, ::Hash(::String, ::JSON::Any))
          schemas = {} of ::String => ::Hash(::String, ::JSON::Any)
          {% for entry in entries %}
            {% if entry[2] %}
              schemas[{{ entry[0] }}] = ::CrystalLLM::Tool::Signature.schema_for({{ entry[1] }})
            {% else %}
              schemas[{{ entry[0] }}] = {"type" => ::JSON::Any.new("string")}
            {% end %}
          {% end %}
          schemas
        end

        {{ @type }}.__declare_inputs([{{ entries.map { |entry| entry[0] }.splat }}] of ::String)
      {% end %}
    end

    # Returns the names of the runtime inputs this agent declares.
    def self.inputs : Array(String)
      input_names
    end

    # :nodoc:
    def self.input_names : Array(String)
      declarations.input_names
    end

    # :nodoc:
    def self.__declare_inputs(names : Array(String)) : Array(String)
      declarations.input_names = names
    end

    # Builds a Chat configured with this agent's declarations and returns
    # it. Keywords matching declared inputs become runtime inputs; the rest
    # (`model`, `provider`, `protocol`, `assume_model_exists`, `context`)
    # are forwarded to `CrystalLLM.chat`. The agent's own `context` comes
    # before one given here.
    #
    #     chat = WorkAssistant.chat
    #     chat.ask "Hello"
    def self.chat(**kwargs) : Chat
      agent = allocate
      options = agent.__agent_take_inputs(kwargs)
      agent.__agent_build(options, persist_instructions: true)
      agent.chat
    end

    # Renders the agent's prompt *name*, `<agent_path>/<name>.txt.ecr`
    # under the prompt roots, with `chat`, the inputs the template names,
    # and *locals*. Call it inside the agent's blocks:
    #
    #     instructions { prompt("instructions", tone: "friendly") }
    #
    # Raises PromptNotFoundError when no root has the file.
    macro prompt(name, **locals)
      {% unless name.is_a?(StringLiteral) || name.is_a?(SymbolLiteral) %}
        {% raise "prompt takes the prompt name as a String literal, got #{name}" %}
      {% end %}
      {% path = @type.name(generic_args: false).stringify.gsub(/::/, "/").underscore.gsub(/-/, "_") + "/" + name.id.stringify %}
      {% filename = path + ".txt.ecr" %}
      {% candidates = ([::CrystalLLM::Prompt::ROOT] + ::CrystalLLM::Prompt::ADDED_ROOTS).map { |root| root + "/" + filename } %}
      {% found = candidates.find { |candidate| file_exists?(candidate) } %}
      {% text = found ? read_file(found) : "" %}
      {% declared = @type.constant("AGENT_INPUT_DECLARATIONS") %}
      {% inputs = declared.empty? ? @type.constant("AGENT_INHERITED_INPUTS") : declared.last %}
      {% given = locals.keys.map(&.stringify) %}
      ::CrystalLLM::Prompt.render({{ path }},
        {% if text.includes?("chat") && !given.includes?("chat") %}chat: chat,{% end %}
        {% for entry in inputs %}
          {% if text.includes?(entry[0]) && !given.includes?(entry[0]) %}{{ entry[0].id }}: __agent_input_value_{{ entry[0].id }},{% end %}
        {% end %}
        {{ locals.double_splat }})
    end

    # Whether the agent class has its conventional instructions prompt.
    #
    # :nodoc:
    def __agent_default_instructions? : Bool
      {% begin %}
        {% path = @type.name(generic_args: false).stringify.gsub(/::/, "/").underscore.gsub(/-/, "_") + "/instructions.txt.ecr" %}
        {{ ([::CrystalLLM::Prompt::ROOT] + ::CrystalLLM::Prompt::ADDED_ROOTS).any? { |root| file_exists?(root + "/" + path) } }}
      {% end %}
    end

    # The agent class's conventional instructions prompt, rendered.
    #
    # :nodoc:
    def __agent_default_instructions : String?
      {% begin %}
        {% path = @type.name(generic_args: false).stringify.gsub(/::/, "/").underscore.gsub(/-/, "_") + "/instructions.txt.ecr" %}
        {% if ([::CrystalLLM::Prompt::ROOT] + ::CrystalLLM::Prompt::ADDED_ROOTS).any? { |root| file_exists?(root + "/" + path) } %}
          prompt("instructions")
        {% else %}
          nil
        {% end %}
      {% end %}
    end

    # The directory the agent's prompts are in: the class name underscored,
    # `Support::BillingAgent` -> "support/billing_agent".
    #
    # :nodoc:
    def self.prompt_agent_path : String
      Support::Utils.underscore(name.gsub("::", "/")).tr("-", "_")
    end

    # Returns a new agent wrapping *chat*, or wrapping a newly built chat
    # when *chat* is nil. Applies the agent's configuration either way.
    # Keywords matching declared inputs (and the *inputs* NamedTuple) become
    # runtime inputs; the rest are forwarded to `CrystalLLM.chat` when the
    # agent builds its own chat. Pass `persist_instructions: false` to apply
    # instructions at runtime only, without persisting them on a persisted
    # record.
    #
    #     agent = WorkAssistant.new
    #     agent.ask "Hello"
    #
    #     WorkAssistant.new(chat: Chat.find(id))
    #
    # A record is wrapped in a `RecordHandle` built for the class of the
    # value given, so give a value of the record's own class (or a
    # `RecordHandle`), not one typed `ChatRecord?`.
    def initialize(*, chat : Chat | ChatRecord | RecordHandle | Nil = nil, inputs = nil, persist_instructions : Bool = true, **kwargs)
      options = __agent_take_inputs(kwargs)
      __agent_assign_inputs(inputs) unless inputs.nil?
      if chat
        target = chat.is_a?(ChatRecord) ? RecordHandle.for(chat) : chat
        __agent_bind(target)
        apply_configuration(target, persist_instructions: persist_instructions)
      else
        __agent_build(options, persist_instructions: persist_instructions)
      end
    end

    @chat : Chat? = nil
    @record : RecordHandle? = nil
    @__agent_given_inputs = [] of String

    # The wrapped Chat. For a persisted chat, the record's `to_llm`.
    def chat : Chat
      @record.try(&.to_llm) || @chat ||
        raise ArgumentError.new("#{self.class.name} has no chat yet: its model and context blocks run before it")
    end

    # The persisted chat record the agent wraps (a value of `chat_class`,
    # or the record given to `new`), or nil for a plain Chat. Its type is
    # the contract, `ChatRecord?`: cast it to the record's class
    # (`record.as(MyChat)`) before calling its methods, since a nilable
    # `ChatRecord` merges the includers' common parent (see
    # `RecordHandle`).
    def record : ChatRecord?
      @record.try(&.record)
    end

    # The handle the agent reaches its persisted record through, or nil
    # for a plain Chat.
    def record_handle : RecordHandle?
      @record
    end

    # Whether *name* was given among the agent's inputs.
    #
    # :nodoc:
    def __agent_input_given?(name : String) : Bool
      @__agent_given_inputs.includes?(name)
    end

    # :nodoc:
    def __agent_require_input(name : String) : Nil
      return if __agent_input_given?(name)

      raise ArgumentError.new("#{self.class.name} was not given its input #{name}")
    end

    # Takes the declared inputs out of *values*, a NamedTuple, and returns
    # the chat options left.
    #
    # :nodoc:
    def __agent_take_inputs(values : T) : Hash(String, ChatOption) forall T
      {% begin %}
        {% declared = @type.constant("AGENT_INPUT_DECLARATIONS") %}
        {% inputs = declared.empty? ? @type.constant("AGENT_INHERITED_INPUTS") : declared.last %}
        {% names = inputs.map { |entry| entry[0] } %}
        {% options = [] of Nil %}
        {% for key in T.keys %}
          {% if key.stringify == "__agent_json_inputs" %}
            __agent_assign_json_inputs(values[:__agent_json_inputs])
          {% elsif names.includes?(key.stringify) %}
            {% entry = inputs.find { |candidate| candidate[0] == key.stringify } %}
            {% if entry[1] %}
              @__agent_input_{{ key.id }} = values[{{ key.symbolize }}]
            {% else %}
              @__agent_input_{{ key.id }} = ::CrystalLLM::Support::JSONValue.any(values[{{ key.symbolize }}])
            {% end %}
            @__agent_given_inputs << {{ key.stringify }} unless @__agent_given_inputs.includes?({{ key.stringify }})
          {% else %}
            {% options << key %}
          {% end %}
        {% end %}
        {% if options.empty? %}
          {} of ::String => ::CrystalLLM::Agent::ChatOption
        {% else %}
          ::CrystalLLM::Agent.chat_options({ {% for key in options %}{{ key.id }}: values[{{ key.symbolize }}], {% end %} })
        {% end %}
      {% end %}
    end

    # Assigns the inputs of *values*, a NamedTuple naming declared inputs
    # only.
    #
    # :nodoc:
    def __agent_assign_inputs(values : T) : Nil forall T
      {% begin %}
        {% declared = @type.constant("AGENT_INPUT_DECLARATIONS") %}
        {% inputs = declared.empty? ? @type.constant("AGENT_INHERITED_INPUTS") : declared.last %}
        {% names = inputs.map { |entry| entry[0] } %}
        {% for key in T.keys %}
          {% raise "#{@type} has no input named #{key}" unless names.includes?(key.stringify) %}
        {% end %}
      {% end %}
      __agent_take_inputs(values)
      nil
    end

    # Assigns inputs a model gave as JSON, converting each to its type.
    # Raises `Tool::Signature::InvalidArgument` for a value of the wrong
    # type. Each `inputs` declaration defines its own.
    #
    # :nodoc:
    def __agent_assign_json_inputs(values : Hash(String, JSON::Any)) : Nil
    end

    # Converts what a model gave for the input *name* to *T*, as a tool's
    # arguments are converted. An input whose type JSON cannot give (a
    # class that is not `JSON::Serializable`) raises
    # `Tool::Signature::InvalidArgument`: give it to `to_tool` instead.
    #
    # :nodoc:
    def self.cast_input(value : JSON::Any, type : T.class, name : String) : T forall T
      {% begin %}
        {% members = T.union? ? T.union_types : [T] %}
        {% castable = members.all? { |member| member == Nil || member == ::JSON::Any || member <= ::String || member <= ::Number || member == ::Bool || member <= ::Array || member <= ::Hash || member <= ::Enum || member <= ::JSON::Serializable } %}
        {% if castable %}
          Tool::Signature.cast(value, T, name)
        {% else %}
          raise Tool::Signature::InvalidArgument.new("#{name} cannot come from the model: give it to to_tool")
        {% end %}
      {% end %}
    end

    # The JSON Schema of each declared input, for the tool `to_tool` makes.
    # Each `inputs` declaration defines its own.
    #
    # :nodoc:
    def __agent_input_schemas : Hash(String, Hash(String, JSON::Any))
      {} of String => Hash(String, JSON::Any)
    end

    # :nodoc:
    def self.input_schemas : Hash(String, Hash(String, JSON::Any))
      allocate.__agent_input_schemas
    end

    # :nodoc:
    # A record's chat is asked for when it is needed, so the record takes
    # the chat options and context first, as ruby_llm's record does.
    def __agent_bind(chat : Chat | RecordHandle) : self
      if chat.is_a?(RecordHandle)
        @record = chat
        @chat = nil
      else
        @record = nil
        @chat = chat
      end
      self
    end

    # Builds the agent's chat with *options* and configures it.
    #
    # :nodoc:
    def __agent_build(options : Hash(String, ChatOption), *, persist_instructions : Bool) : Nil
      context_value = resolved_context
      __agent_bind(build_chat(options, context_value))
      apply_configuration(chat, persist_instructions: persist_instructions, resolved_context: context_value)
    end

    # Resolves a deferred context before the chat is built.
    #
    # :nodoc:
    def resolved_context : Context?
      evaluate(self.class.declared_context)
    end

    # :nodoc:
    def build_chat(options : Hash(String, ChatOption), context_value : Context?) : Chat
      kwargs = resolved_chat_kwargs(options)
      model = kwargs["model"]?
      model = model.id if model.is_a?(Model)
      provider = kwargs["provider"]?.as?(String)
      protocol = kwargs["protocol"]?.as?(String)
      assume = kwargs["assume_model_exists"]? == true
      model_id = model.as?(String)
      context_value ||= kwargs["context"]?.as?(Context)
      if context_value
        context_value.chat(model: model_id, provider: provider, protocol: protocol, assume_model_exists: assume)
      else
        CrystalLLM.chat(model: model_id, provider: provider, protocol: protocol, assume_model_exists: assume)
      end
    end

    # Applies the agent's declarations to *target*, a Chat or a persisted
    # record, as ruby_llm's `Agent.apply_configuration` does.
    #
    # Divergence: ruby_llm's prepended modules (`ContextBudget`, `Callbacks`,
    # `JoinCallbacks`) run after the base configuration, in that order; here
    # the same steps run at the end of this method.
    #
    # :nodoc:
    def apply_configuration(target : Chat | RecordHandle, *, persist_instructions : Bool,
                            resolved_context : Context? | Unresolved = Unresolved.new,
                            chat_options : Hash(String, ChatOption) = {} of String => ChatOption) : Nil
      apply_chat_options(target, chat_options)
      apply_context(target, resolved_context)
      apply_instructions(target, persist: persist_instructions)
      llm = target.is_a?(RecordHandle) ? target.to_llm : target
      apply_tools(llm)
      apply_passthrough_options(llm)
      apply_thinking(llm)
      apply_citations(llm)
      apply_end_user(llm)
      apply_caching(llm)
      apply_compaction(llm)
      apply_code_execution(llm)
      apply_skills(llm)
      apply_file_store(target, llm)
      apply_tool_options(llm)
      apply_provider_options(llm)
      apply_headers(llm)
      apply_schema(llm)
      apply_fallbacks(llm)
      apply_rescue_handlers(llm)
      llm.agent_class = self.class
      apply_context_budget(llm)
      apply_callbacks(llm)
      apply_join_callbacks(llm)
    end

    # The default of `apply_configuration`'s *resolved_context*: resolve it
    # from the declaration.
    #
    # :nodoc:
    struct Unresolved
    end

    # A record that takes a context (`with_context`) is given it before it
    # builds its chat; a record's chat is built here only when there is a
    # context or an owner to set on it.
    private def apply_context(target : Chat | RecordHandle, resolved : Context? | Unresolved) : Nil
      value = resolved.is_a?(Unresolved) ? evaluate(self.class.declared_context) : resolved
      if target.is_a?(RecordHandle)
        target.with_context(value) if value && !target.context.same?(value)
        return if value.nil? && self.class.declarations.owner.nil?

        target = target.to_llm
      end
      target.with_context(value) if value && !target.context.same?(value)
      apply_owner(target)
    end

    private def apply_instructions(target : Chat | RecordHandle, *, persist : Bool, persistent_only : Bool = false) : Nil
      instructions = resolved_instructions(target, persist: persist, persistent_only: persistent_only)
      if target.is_a?(RecordHandle) && rails_chat_record?(target) && instructions_persisted?(target, instructions)
        instructions.reject! { |entry| entry[2] }
      end
      instructions.each do |(value, instruction, persisted)|
        if target.is_a?(RecordHandle)
          target.with_instructions(value, append: instruction.append, cache_until_here: instruction.cache_until_here,
            persist: rails_chat_record?(target) ? persisted : true)
        else
          target.with_instructions(value, append: instruction.append, cache_until_here: instruction.cache_until_here)
        end
      end
    end

    private def resolved_instructions(target : Chat | RecordHandle, *, persist : Bool,
                                      persistent_only : Bool) : Array({String, Instruction | Default, Bool})
      resolved = [] of {String, Instruction | Default, Bool}
      instructions_config.each do |instruction|
        next if persistent_only && !instruction.persist

        value = resolved_instruction_value(instruction)
        next if value.nil? || value.strip.empty?

        resolved << {value, instruction, rails_chat_record?(target) && persist && instruction.persist}
      end
      resolved
    end

    # Applying an agent to a record on every request would otherwise
    # rewrite the same system rows each time, behind the conversation.
    private def instructions_persisted?(record : RecordHandle, instructions : Array({String, Instruction | Default, Bool})) : Bool
      persistent = instructions.select(&.[2])
      replacement = persistent.rindex { |entry| !entry[1].append }
      return false unless replacement

      record.system_instructions_persisted?(persistent[replacement..].map { |entry| {entry[0], entry[1].cache_until_here} })
    end

    private def instructions_config : Array(Instruction | Default)
      own = self.class.declarations.instruction_declarations
      if (own && !own.empty?) || !__agent_default_instructions?
        return self.class.instruction_declarations.map(&.as(Instruction | Default))
      end

      [Default.new.as(Instruction | Default)]
    end

    # The conventional instructions prompt standing in for declarations.
    #
    # :nodoc:
    struct Default
      def append : Bool
        false
      end

      def persist : Bool
        true
      end

      def cache_until_here : Bool
        false
      end
    end

    private def resolved_instruction_value(instruction : Default) : String?
      __agent_default_instructions
    end

    private def resolved_instruction_value(instruction : Instruction) : String?
      evaluate(instruction.value)
    end

    private def apply_tools(chat : Chat) : Nil
      declarations = self.class.declarations
      tools = evaluate(declarations.tools)
      chat.with_tools(tools.map(&.build), defer: evaluate(declarations.tools_defer)) unless tools.empty?

      servers = evaluate(declarations.mcp)
      unless servers.empty?
        defer = evaluate(declarations.mcp_defer)
        # One server at a time: `Chat#with_mcp` takes each kind, but not a
        # value that may be any of them.
        servers.each do |server|
          case server
          when MCP             then chat.with_mcp(server, defer: defer)
          when MCP::Definition then chat.with_mcp(server, defer: defer)
          else                      chat.with_mcp(server, defer: defer)
          end
        end
      end

      evaluate(declarations.provider_tools).each { |entry| chat.with_provider_tools(entry) }
    end

    private def apply_tool_options(chat : Chat) : Nil
      Agent.apply_tool_options(chat, evaluate(self.class.declarations.tool_options))
    end

    private def apply_passthrough_options(chat : Chat) : Nil
      declarations = self.class.declarations
      declarations.temperature.try { |value| chat.with_temperature(value) }
      declarations.max_output_tokens.try { |value| chat.with_max_output_tokens(value) }
    end

    private def apply_thinking(chat : Chat) : Nil
      case thinking = self.class.declarations.thinking
      when false then chat.with_thinking(false)
      when Hash  then thinking.empty? ? chat.with_thinking : chat.with_thinking(thinking)
      end
    end

    private def apply_citations(chat : Chat) : Nil
      self.class.declarations.citations.try { |value| chat.with_citations(value) }
    end

    private def apply_end_user(chat : Chat) : Nil
      value = evaluate(self.class.declarations.end_user)
      chat.with_end_user(value) unless value.nil?
    end

    private def apply_caching(chat : Chat) : Nil
      self.class.declarations.caching.try(&.call(self, chat))
    end

    private def apply_compaction(chat : Chat) : Nil
      case compaction = self.class.declarations.compaction
      when false then chat.with_compaction(false)
      when Hash  then chat.with_compaction(compaction)
      end
    end

    private def apply_code_execution(chat : Chat) : Nil
      case declaration = self.class.declarations.code_execution
      when Nil  then nil
      when Bool then chat.with_code_execution(false)
      when Proc then chat.with_code_execution(declaration.call(self))
      else           chat.with_code_execution(declaration)
      end
    end

    private def apply_skills(chat : Chat) : Nil
      case skills = self.class.declarations.skills
      when Bool  then chat.with_skills(skills)
      when Array then chat.with_skills(skills)
      end
    end

    # A declaration without a store gives a record its own store (see
    # `RecordHandle#with_file_store`), as ruby_llm's agent calls the
    # record's `with_file_store`.
    private def apply_file_store(target : Chat | RecordHandle, chat : Chat) : Nil
      case declaration = self.class.declarations.file_store
      when false then chat.with_file_store(nil)
      when FileStoreDeclaration
        store = declaration.store
        if store.nil?
          return target.with_file_store(inline_limit: declaration.inline_limit, tools: declaration.tools) if target.is_a?(RecordHandle)
          return chat.with_file_store(inline_limit: declaration.inline_limit, tools: declaration.tools)
        end

        chat.with_file_store(evaluate(store), inline_limit: declaration.inline_limit, tools: declaration.tools)
      end
    end

    private def apply_provider_options(chat : Chat) : Nil
      value = evaluate(self.class.declarations.provider_options)
      chat.with_provider_options(value) if value && !value.empty?
    end

    private def apply_headers(chat : Chat) : Nil
      value = evaluate(self.class.declarations.headers)
      chat.with_headers(value) if value && !value.empty?
    end

    private def apply_schema(chat : Chat) : Nil
      validation = self.class.declarations.schema_validation
      validator = validation.validator.try(&.call(self))
      retries = validation.retries || 1
      case value = evaluate(self.class.declarations.schema)
      when Hash   then chat.with_schema(value, validate: validator, retries: retries)
      when Schema then chat.with_schema(value, validate: validator, retries: retries)
      end
    end

    private def apply_fallbacks(chat : Chat) : Nil
      models = self.class.declarations.fallbacks
      options = self.class.declarations.fallback_options
      return unless !models.empty? || options.try(&.[:drop_unsupported])

      chat.with_fallbacks(models, on: options.try(&.[:on]) || Fallback::DEFAULT_ERRORS,
        drop_unsupported: options.try(&.[:drop_unsupported]) || false)
    end

    private def apply_rescue_handlers(chat : Chat) : Nil
      chat.rescuer = self.class.rescue_handlers? ? self : nil
    end

    # Evaluates a declaration: a Deferred runs on the agent, anything else
    # is the value itself.
    #
    # :nodoc:
    def evaluate(value)
      value.is_a?(Deferred) ? value.call(self) : value
    end

    # The Chat conversation API, delegated to the wrapped chat without
    # adapting its return values. The setters return the chat, so calls can
    # be chained there.
    delegate with_instructions, with_tools, with_mcp, with_provider_tools, with_tool_options, with_model,
      with_temperature, with_max_output_tokens, with_thinking, with_citations, with_context_budget,
      with_end_user, with_owner, with_compaction, with_caching, with_skills, with_file_store, with_context,
      with_provider_options, with_headers, with_schema, with_fallbacks, with_code_execution, cancel, cache_until_here,
      to: chat

    delegate model, model_id, provider, messages, tools, deferred_tools, mcp, provider_tools, tool_options,
      provider_options, headers, schema, concurrency, caching, citations, compaction, context_budget, context,
      end_user, fallbacks, thinking, temperature, max_output_tokens, skills, file_store, code_execution, complete?,
      cancelled?,
      pending_tasks, add_message, add_completion, tokens, cost, render, queue,
      queued_messages, withdraw, join_queued_messages, to: chat

    # Delegates to `Chat#waiting?`. An agent bound to a record sends this
    # and the four methods below to the record when it answers them (see
    # `ChatRecord`), as ruby_llm's does, so the questions are those any
    # process recorded, and the decisions are saved.
    def waiting? : Bool
      operations.waiting?
    end

    # Delegates to `Chat#pending_questions`.
    def pending_questions : Array(Question)
      operations.pending_questions
    end

    # Delegates to `Chat#approve`, and returns the wrapped chat.
    def approve(question : Question | ToolCall | String, *, remember : Bool = false, arguments = nil) : Chat
      operations.approve(question, remember: remember, arguments: Chat::ToolCallState.arguments_hash(arguments))
      chat
    end

    # Delegates to `Chat#answer`, and returns the wrapped chat.
    def answer(question : Question | String, value = nil, **values) : Chat
      given = value.nil? ? nil : Support::JSONValue.any(value)
      answer(question, given, Support::JSONValue.object(**values))
    end

    # The form `Question#answer` calls, with the answer as JSON values.
    #
    # :nodoc:
    def answer(question : Question | String, value : JSON::Any?, values : Hash(String, JSON::Any)) : Chat
      operations.answer(question, value, values)
      chat
    end

    # Delegates to `Chat#decline`, and returns the wrapped chat.
    def decline(question : Question | ToolCall | String, note = nil) : Chat
      operations.decline(question, note)
      chat
    end

    # Delegates to `Chat#each`, which is deprecated: iterate `messages`.
    def each(& : Message ->) : Nil
      chat.each { |message| yield message }
    end

    # Delegates to `Chat#before_request`.
    def before_request(&block : Protocol::Payload ->) : Chat
      chat.before_request(&block)
    end

    # Delegates to `Chat#before_message`.
    def before_message(&block : ->) : Chat
      chat.before_message(&block)
    end

    # Delegates to `Chat#after_message`.
    def after_message(&block : Message ->) : Chat
      chat.after_message(&block)
    end

    # Delegates to `Chat#before_tool_call`.
    def before_tool_call(&block : ToolCall ->) : Chat
      chat.before_tool_call(&block)
    end

    # Delegates to `Chat#around_tool_call`.
    def around_tool_call(&block : ToolCall, Proc(Chat::ToolOutcome) -> _) : Chat
      chat.around_tool_call(&block)
    end

    # Delegates to `Chat#after_tool_result`.
    def after_tool_result(&block : Tool::Content ->) : Chat
      chat.after_tool_result(&block)
    end

    # Delegates to `Chat#after_tool_progress`.
    def after_tool_progress(&block : ToolCall, Progress ->) : Chat
      chat.after_tool_progress(&block)
    end

    # Delegates to `Chat#before_fallback`.
    def before_fallback(&block : Fallback ->) : Chat
      chat.before_fallback(&block)
    end

    # Delegates to `Chat#after_fallback`.
    def after_fallback(&block : Fallback ->) : Chat
      chat.after_fallback(&block)
    end

    # Delegates to `Chat#around_join`.
    def around_join(&block : QueuedMessage, Chat::Join ->) : Chat
      chat.around_join(&block)
    end

    # Delegates to `Chat#after_file_write`.
    def after_file_write(&block : StoredFile ->) : Chat
      chat.after_file_write(&block)
    end

    # Delegates to `Chat#convert_unsupported_attachments`.
    def convert_unsupported_attachments(&block : Attachment -> Attachment?) : Chat
      chat.convert_unsupported_attachments(&block)
    end

    # Delegates to `Chat#ask`, routing exceptions through the handlers
    # declared with `rescue_from`. An agent bound to a record sends this and
    # the operations below to the record when it answers them, as ruby_llm's
    # does (see `RecordHandle`), so the record persists what they run.
    def ask(message : String | MCP::Prompt | Nil = nil, *, with attachments = nil) : Message
      rescuing { operations.ask(message, with: attachments) }
    end

    # :ditto:
    def ask(message : String | MCP::Prompt | Nil = nil, *, with attachments = nil, &block : CrystalLLM::Chunk ->) : Message
      rescuing { operations.ask(message, with: attachments, &block) }
    end

    # Delegates to `Chat#say`, the alias for `Chat#ask`, with `rescue_from`
    # handling.
    def say(message : String | MCP::Prompt | Nil = nil, *, with attachments = nil) : Message
      rescuing { operations.say(message, with: attachments) }
    end

    # :ditto:
    def say(message : String | MCP::Prompt | Nil = nil, *, with attachments = nil, &block : CrystalLLM::Chunk ->) : Message
      rescuing { operations.say(message, with: attachments, &block) }
    end

    # Stages a message through `Chat#ask_later` without calling the
    # provider. Returns the wrapped chat, also when a `rescue_from` handler
    # dealt with an exception.
    def ask_later(message : String | MCP::Prompt | Nil = nil, *, with attachments = nil) : Chat
      rescuing do
        operations.ask_later(message, with: attachments)
        nil.as(Message?)
      end
      chat
    end

    # Delegates to `Chat#complete`, routing exceptions through the handlers
    # declared with `rescue_from`.
    def complete : Message?
      rescuing { operations.complete }
    end

    # :ditto:
    def complete(&block : CrystalLLM::Chunk ->) : Message?
      rescuing { operations.complete(&block) }
    end

    # Generates one response through `Chat#generate` without executing
    # tools. Returns a Message. Exceptions use `rescue_from` handlers.
    def generate : Message
      rescuing { operations.generate }
    end

    # :ditto:
    def generate(&block : CrystalLLM::Chunk ->) : Message
      rescuing { operations.generate(&block) }
    end

    # Runs pending tools through `Chat#run_tools`, respecting approval
    # decisions. Returns the wrapped chat. Exceptions use `rescue_from`
    # handlers.
    def run_tools : Chat
      rescuing do
        operations.run_tools
        nil.as(Message?)
      end
      chat
    end

    # Advances the conversation through `Chat#step`. Returns a Message or
    # nil when no progress is possible. Exceptions use `rescue_from`
    # handlers.
    def step : Message?
      rescuing { operations.step }
    end

    # :ditto:
    def step(&block : CrystalLLM::Chunk ->) : Message?
      rescuing { operations.step(&block) }
    end

    # Counts request tokens through `Chat#count_tokens` without generating
    # a response. Exceptions use `rescue_from` handlers, whose value cannot
    # stand in for the count: the exception is raised again.
    def count_tokens(message : String? = nil) : Int64
      rescuing { operations.count_tokens(message) }
    end

    # Compacts the model context through `Chat#compact` and returns its
    # Message, or nil when there is nothing to compact. Exceptions use
    # `rescue_from` handlers.
    def compact(*, instructions : String? = nil, model : String | Model | Nil = nil) : Message?
      rescuing { operations.compact(instructions: instructions, model: model) }
    end

    # Runs the `rescue_from` handler matching *exception* and returns its
    # value, or re-raises when no handler matches. The chat operations call
    # this for you.
    #
    # Divergence: a handler's value stands in for an operation's only when
    # it is a Message or nil (see `Chat::Rescuable`); a handler that returns
    # anything else has the exception raised again.
    def rescue_with_handler(exception : Exception) : Message?
      # Naming the type compiles this method for every agent class, each
      # with its own handlers.
      {% @type %}
      value = super
      return value if value.is_a?(Message) || value.nil?

      @handled = {exception, Tool.result(value)}
      raise exception
    end

    @handled : {Exception, ToolResult}? = nil

    # What a `rescue_from` handler returned for *exception* that could not
    # stand in for the operation's Message, or nil when none did. An
    # AgentTool returns it as the call's result.
    #
    # :nodoc:
    def handled_value(exception : Exception) : ToolResult?
      handled = @handled
      handled[1] if handled && handled[0].same?(exception)
    end

    private def rescuing(& : -> T) : T forall T
      chat.rescuing_with(self) { yield }
    end

    # What the operations run on: the record's handle, which sends each to
    # the record or its `to_llm`, or the Chat.
    private def operations : RecordHandle | Chat
      @record || chat
    end
  end
end

require "./agent/callbacks"
require "./agent/context_budget"
require "./agent/join_callbacks"
require "./agent/model_options"
require "./agent/ownership"
require "./agent/tool_conversion"
require "./agent/chat_record"
require "./agent_tool"
