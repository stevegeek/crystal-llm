# ported from lib/ruby_llm/support/rescuable.rb @ ruby_llm 2.3.0
module CrystalLLM
  module Support
    # The `rescue_from` macro Agent, Tool, and MCP share: handlers named with
    # `with:` or given as a block, searched in reverse declaration order from
    # the class up through its ancestors when an exception is raised, and run
    # on the instance whose work raised.
    #
    #     class ApplicationTool < CrystalLLM::Tool
    #       rescue_from Exception, with: :report_failure
    #
    #       rescue_from IO::Error do |error|
    #         {error: "The service didn't answer (#{error.class.name}). Try again later."}
    #       end
    #
    #       private def report_failure(error)
    #         {error: "This tool failed unexpectedly. Trying the same call again won't help."}
    #       end
    #     end
    #
    # Divergence: ruby_llm keeps the handlers in a list it searches at run
    # time, with `const_get`, `instance_exec`, and `Method#arity`. Crystal has
    # none of those, so the list is built while compiling:
    #
    # - A block handler becomes a method of the class, so it runs on the
    #   instance as `instance_exec` makes it in Ruby. A block that takes no
    #   parameter does not receive the exception.
    # - A handler named with `with:` is called with the exception, or with no
    #   arguments when it declares none.
    # - An exception class named as a String is looked up when the handlers
    #   are compiled, after every file is loaded; a name that resolves to
    #   nothing never matches, as in Ruby.
    # - What Ruby raises as ArgumentError when a class is declared (a handler
    #   missing, both `with:` and a block, something that is not an exception
    #   class) is a compile error.
    # - `rescue_with_handler` returns the union of what the handlers of the
    #   class return. An including class that needs one type overrides it
    #   and converts `super`, as Tool does.
    # - `rescue_handler_for` returns the name of the handler method, which is
    #   all its callers ask: whether there is one.
    #
    # :nodoc:
    module Rescuable
      macro included
        # :nodoc:
        RESCUE_HANDLERS = [] of Nil

        macro inherited
          # :nodoc:
          RESCUE_HANDLERS = [] of Nil
        end

        # Registers a handler for the exceptions an instance's work raises.
        # See `Support::Rescuable`.
        macro rescue_from(*exception_classes, with handler = nil, &block)
          \{% raise "rescue_from needs a handler: pass with: or a block" unless handler || block %}
          \{% raise "rescue_from takes with: or a block, not both" if handler && block %}
          \{% raise "rescue_from needs an exception class or its name" if exception_classes.empty? %}
          \{% raise "a rescue_from block takes the exception, or nothing" if block && block.args.size > 1 %}
          \{% for exception_class in exception_classes %}
            \{% unless exception_class.is_a?(Path) || exception_class.is_a?(StringLiteral) || exception_class.is_a?(Generic) %}
              \{% raise "#{exception_class} is not an exception class or its name" %}
            \{% end %}
          \{% end %}
          \{% resolved_classes = exception_classes.map { |exception_class| exception_class.is_a?(Path) ? (exception_class.resolve? || exception_class) : exception_class } %}
          \{% if block %}
            \{% method_name = "__rescue_handler_#{@type.name.gsub(/[^A-Za-z0-9]/, "_").id}_#{RESCUE_HANDLERS.size}" %}
            # :nodoc:
            def \{{ method_name.id }}(\{{ block.args.splat }})
              \{{ block.body }}
            end
            \{% RESCUE_HANDLERS << {resolved_classes, method_name, block.args.size} %}
          \{% else %}
            \{% RESCUE_HANDLERS << {resolved_classes, handler.id.stringify, nil} %}
          \{% end %}
        end

        # Returns the name of the handler method for *exception*, searched
        # from this class up through *within*, or through every ancestor
        # without it. Nil when no handler matches.
        def self.rescue_handler_for(exception : Exception, *, within : Class? = nil) : String?
          \{% begin %}
            \{% for type in [@type.instance] + @type.instance.ancestors %}
              \{% if !type.module? && type.has_constant?("RESCUE_HANDLERS") %}
                \{% handlers = type.constant("RESCUE_HANDLERS") %}
                \{% for offset in 0...handlers.size %}
                  \{% entry = handlers[handlers.size - 1 - offset] %}
                  \{% for exception_class in entry[0] %}
                    \{% resolved = exception_class.is_a?(StringLiteral) ? parse_type(exception_class).resolve? : exception_class.resolve %}
                    \{% if resolved %}
                      return \{{ entry[1] }} if exception.is_a?(\{{ resolved }})
                    \{% end %}
                  \{% end %}
                \{% end %}
                return nil if within && within.name == \{{ type.name.stringify }}
              \{% end %}
            \{% end %}
          \{% end %}
          nil
        end

        # Whether this class or an ancestor declares a handler.
        def self.rescue_handlers? : Bool
          \{% begin %}
            \{% found = false %}
            \{% for type in [@type.instance] + @type.instance.ancestors %}
              \{% if !type.module? && type.has_constant?("RESCUE_HANDLERS") && !type.constant("RESCUE_HANDLERS").empty? %}
                \{% found = true %}
              \{% end %}
            \{% end %}
            \{{ found }}
          \{% end %}
        end
      end

      # Whether a `rescue_from` handler takes *exception*.
      #
      # :nodoc:
      def rescues?(exception : Exception) : Bool
        !self.class.rescue_handler_for(exception).nil?
      end

      # Runs the `rescue_from` handler matching *exception* and returns its
      # value, or re-raises when no handler matches.
      def rescue_with_handler(exception : Exception)
        {% begin %}
          {% for type in [@type] + @type.ancestors %}
            {% if !type.module? && type.has_constant?("RESCUE_HANDLERS") %}
              {% handlers = type.constant("RESCUE_HANDLERS") %}
              {% for offset in 0...handlers.size %}
                {% entry = handlers[handlers.size - 1 - offset] %}
                {% arity = entry[2] %}
                {% if arity == nil %}
                  {% method = nil %}
                  {% for owner in [@type] + @type.ancestors %}
                    {% method = method || ((!owner.module? || owner.type_vars.empty?) && owner.methods.find { |candidate| candidate.name == entry[1] }) %}
                  {% end %}
                  {% raise "rescue_from: #{@type} has no handler method named #{entry[1].id}" unless method %}
                  {% arity = method.args.size %}
                {% end %}
                {% for exception_class in entry[0] %}
                  {% resolved = exception_class.is_a?(StringLiteral) ? parse_type(exception_class).resolve? : exception_class.resolve %}
                  {% if resolved %}
                    {% unless resolved.module? || resolved <= ::Exception %}
                      {% raise "rescue_from: #{resolved} is not an exception class" %}
                    {% end %}
                    if exception.is_a?({{ resolved }})
                      {% if arity == 0 %}
                        return {{ entry[1].id }}
                      {% else %}
                        return {{ entry[1].id }}(exception)
                      {% end %}
                    end
                  {% end %}
                {% end %}
              {% end %}
            {% end %}
          {% end %}
        {% end %}
        raise exception
      end
    end
  end
end
