# ported from lib/ruby_llm/agent/callbacks.rb @ ruby_llm 2.3.0
module CrystalLLM
  class Agent
    # The Agent callback macros, such as `Agent.after_message`, which
    # register the Chat callback of the same name on every chat an agent
    # builds or finds. Each runs on the agent, like a Rails callback on its
    # record. An agent that configures a chat again, as `Agent.new(chat:)`
    # does for a chat from `Agent.chat`, takes over the callbacks already
    # registered instead of adding them twice. As for `rescue_from`
    # handlers, the agent behind a chat from `Agent.chat` or `Agent.find`
    # is bound to it without running `initialize`, so read inputs and
    # `chat` rather than instance variables `initialize` sets.
    #
    #     class SupportAgent < CrystalLLM::Agent
    #       inputs ticket : Ticket
    #
    #       after_message :log_reply, if: -> { ticket.urgent? }
    #       before_tool_call { |tool_call| Log.info { "Calling #{tool_call.name}" } }
    #
    #       private def log_reply(message)
    #         ticket.notes << message.content
    #       end
    #     end
    #
    # Name a method or pass a block; the method receives the callback's
    # arguments when it takes them, and a block's parameters are the
    # callback's. `if:` and `unless:` take a method name, a `-> { }`
    # literal (taking the callback's arguments or none), or an Array of
    # them. `around_tool_call` receives the ToolCall and a Proc that runs
    # the tool: a method yields to run it (or takes the Proc as a second
    # argument), a block takes it as its second parameter. When `if:` or
    # `unless:` skips an around callback, the tool runs without it. A method
    # or block that never runs the tool answers the call with what it
    # returns, as `Chat#around_tool_call` describes.
    # Subclasses inherit the callbacks declared when they are defined.
    #
    # Divergences: the callbacks are compiled, so a method name, both a
    # name and a block, neither, or an option besides `if:` and `unless:`
    # are compile errors (ruby_llm: ArgumentError), and a callback is
    # declared in the class body.
    #
    # :nodoc:
    HOOKS = %w[before_request before_message after_message before_tool_call around_tool_call after_tool_result
      after_tool_progress before_fallback after_fallback after_file_write]

    # A declared callback, which registers itself on a chat.
    #
    # :nodoc:
    struct Callback
      getter hook : String

      def initialize(@hook : String, @register : Proc(Chat, Hash(String, Chat::Rescuable::Rescuer), String, Nil))
      end

      def register(chat : Chat, receivers : Hash(String, Chat::Rescuable::Rescuer), key : String) : Nil
        @register.call(chat, receivers, key)
      end
    end

    # :nodoc:
    def self.chat_callbacks : Array(Callback)
      declarations.chat_callbacks
    end

    # :nodoc:
    def self.__declare_callback(hook : String, &register : Chat, Hash(String, Chat::Rescuable::Rescuer), String -> Nil) : Nil
      declarations.chat_callbacks << Callback.new(hook, register)
      nil
    end

    # Defines the method a callback macro declares and registers it. Each
    # of *params* is `{name, type}`, the callback's arguments.
    #
    # :nodoc:
    macro __callback(hook, params, around, method_name, **conditions, &block)
      {% unknown = conditions.keys.reject { |key| key.stringify == "if" || key.stringify == "unless" } %}
      {% unless unknown.empty? %}
        {% raise "#{hook.id} takes if: and unless:, got #{unknown.join(", ").id}" %}
      {% end %}
      {% if (method_name.is_a?(NilLiteral) && !block) || (!method_name.is_a?(NilLiteral) && block) %}
        {% raise "#{hook.id} takes a method name or a block, not both or neither" %}
      {% end %}
      {% ::CrystalLLM::Agent::BLOCKS << nil %}{% number = ::CrystalLLM::Agent::BLOCKS.size %}
      {% args = params.map { |param| param[0].id } %}
      {% ifs = conditions[:if] %}
      {% ifs = ifs.is_a?(NilLiteral) ? [] of Nil : (ifs.is_a?(ArrayLiteral) ? ifs : [ifs]) %}
      {% unlesses = conditions[:unless] %}
      {% unlesses = unlesses.is_a?(NilLiteral) ? [] of Nil : (unlesses.is_a?(ArrayLiteral) ? unlesses : [unlesses]) %}
      # :nodoc:
      def __agent_callback_{{ number }}({% for param in params %}{{ param[0].id }} : {{ param[1] }}, {% end %}){% unless around %} : ::Nil{% end %}
        {% for group in [{ifs, "unless"}, {unlesses, "if"}] %}
          {% for condition in group[0] %}
            {{ group[1].id }} (
              {% if condition.is_a?(SymbolLiteral) || condition.is_a?(StringLiteral) %}
                \{% begin %}
                  \{% found = nil %}
                  \{% for type in [@type] + @type.ancestors %}
                    \{% found = found || type.methods.find { |candidate| candidate.name == {{ condition.id.stringify }} } %}
                  \{% end %}
                  \{% raise "#{@type} has no method {{ condition.id }} for {{ hook.id }}" unless found %}
                  \{% if found.args.empty? %}
                    {{ condition.id }}
                  \{% else %}
                    {{ condition.id }}({{ args.splat }})
                  \{% end %}
                \{% end %}
              {% elsif condition.is_a?(ProcLiteral) %}
                begin
                  {% for arg, index in condition.args %}
                    {% unless arg.name.id == args[index].id %}{{ arg.name.id }} = {{ args[index] }}{% end %}
                  {% end %}
                  {{ condition.body }}
                end
              {% else %}
                {% raise "#{hook.id} conditions are method names or -> { } literals, got #{condition}" %}
              {% end %}
            )
              return{% if around %} {{ args[1] }}.call{% end %}
            end
          {% end %}
        {% end %}
        {% if block %}
          {% for arg, index in block.args %}
            {% unless arg.id == args[index].id %}{{ arg.id }} = {{ args[index] }}{% end %}
          {% end %}
          {{ block.body }}
        {% else %}
          \{% begin %}
            \{% found = nil %}
            \{% for type in [@type] + @type.ancestors %}
              \{% found = found || type.methods.find { |candidate| candidate.name == {{ method_name.id.stringify }} } %}
            \{% end %}
            \{% raise "#{@type} has no method {{ method_name.id }} for {{ hook.id }}" unless found %}
            {% if around %}
              \{% if found.args.size >= 2 %}
                {{ method_name.id }}({{ args.splat }})
              \{% elsif found.args.size == 1 %}
                {{ method_name.id }}({{ args[0] }}) { {{ args[1] }}.call }
              \{% else %}
                {{ method_name.id }} { {{ args[1] }}.call }
              \{% end %}
            {% else %}
              \{% if found.args.empty? %}
                {{ method_name.id }}
              \{% else %}
                {{ method_name.id }}({{ args.splat }})
              \{% end %}
            {% end %}
          \{% end %}
        {% end %}
        {% unless around %}nil{% end %}
      end

      {{ @type }}.__declare_callback({{ hook }}) do |__agent_chat, __agent_receivers, __agent_key|
        __agent_chat.{{ hook.id }} do {% unless args.empty? %}|{{ args.splat }}|{% end %}
          __agent_receivers[__agent_key].as({{ @type }}).__agent_callback_{{ number }}({{ args.splat }})
        end
        nil
      end
    end

    # Registers a `Chat#before_request` callback on every chat the agent
    # builds or finds. See `Agent::HOOKS`.
    macro before_request(method_name = nil, **conditions, &block)
      __callback("before_request", [{"payload", ::CrystalLLM::Protocol::Payload}], false, {{ method_name }}, {{ conditions.double_splat }}) {{ block }}
    end

    # Registers a `Chat#before_message` callback on every chat the agent
    # builds or finds. See `Agent::HOOKS`.
    macro before_message(method_name = nil, **conditions, &block)
      __callback("before_message", [] of Nil, false, {{ method_name }}, {{ conditions.double_splat }}) {{ block }}
    end

    # Registers a `Chat#after_message` callback on every chat the agent
    # builds or finds, `Agent.find` records included. See `Agent::HOOKS`.
    macro after_message(method_name = nil, **conditions, &block)
      __callback("after_message", [{"message", ::CrystalLLM::Message}], false, {{ method_name }}, {{ conditions.double_splat }}) {{ block }}
    end

    # Registers a `Chat#before_tool_call` callback on every chat the agent
    # builds or finds. See `Agent::HOOKS`.
    macro before_tool_call(method_name = nil, **conditions, &block)
      __callback("before_tool_call", [{"tool_call", ::CrystalLLM::ToolCall}], false, {{ method_name }}, {{ conditions.double_splat }}) {{ block }}
    end

    # Registers a `Chat#around_tool_call` callback on every chat the agent
    # builds or finds. The method or block receives the ToolCall and a
    # Proc that runs the tool:
    #
    #     around_tool_call :in_tenant
    #
    #     private def in_tenant(tool_call, &)
    #       Tenant.with(account) { yield }
    #     end
    #
    # When `if:` or `unless:` skips the callback, the tool runs without it.
    # A method or block that never runs the tool answers the call with what
    # it returns, as `Chat#around_tool_call` describes.
    # See `Agent::HOOKS`.
    macro around_tool_call(method_name = nil, **conditions, &block)
      __callback("around_tool_call", [{"tool_call", ::CrystalLLM::ToolCall}, {"run", ::Proc(::CrystalLLM::Chat::ToolOutcome)}], true, {{ method_name }}, {{ conditions.double_splat }}) {{ block }}
    end

    # Registers a `Chat#after_tool_result` callback on every chat the agent
    # builds or finds. See `Agent::HOOKS`.
    macro after_tool_result(method_name = nil, **conditions, &block)
      __callback("after_tool_result", [{"result", ::CrystalLLM::Tool::Content}], false, {{ method_name }}, {{ conditions.double_splat }}) {{ block }}
    end

    # Registers a `Chat#after_tool_progress` callback on every chat the
    # agent builds or finds. See `Agent::HOOKS`.
    macro after_tool_progress(method_name = nil, **conditions, &block)
      __callback("after_tool_progress", [{"tool_call", ::CrystalLLM::ToolCall}, {"progress", ::CrystalLLM::Progress}], false, {{ method_name }}, {{ conditions.double_splat }}) {{ block }}
    end

    # Registers a `Chat#before_fallback` callback on every chat the agent
    # builds or finds. See `Agent::HOOKS`.
    macro before_fallback(method_name = nil, **conditions, &block)
      __callback("before_fallback", [{"fallback", ::CrystalLLM::Fallback}], false, {{ method_name }}, {{ conditions.double_splat }}) {{ block }}
    end

    # Registers a `Chat#after_fallback` callback on every chat the agent
    # builds or finds. See `Agent::HOOKS`.
    macro after_fallback(method_name = nil, **conditions, &block)
      __callback("after_fallback", [{"fallback", ::CrystalLLM::Fallback}], false, {{ method_name }}, {{ conditions.double_splat }}) {{ block }}
    end

    # Registers a `Chat#after_file_write` callback on every chat the agent
    # builds or finds. See `Agent::HOOKS`.
    macro after_file_write(method_name = nil, **conditions, &block)
      __callback("after_file_write", [{"file", ::CrystalLLM::StoredFile}], false, {{ method_name }}, {{ conditions.double_splat }}) {{ block }}
    end

    private def apply_callbacks(chat : Chat) : Nil
      callbacks = self.class.declarations.chat_callbacks
      return if callbacks.empty?

      receivers = chat.agent_callback_receivers
      key = self.class.name
      registered = receivers.has_key?(key)
      receivers[key] = self
      return if registered

      callbacks.each { |callback| chat.agent_callback(key, callback) }
    end
  end
end
