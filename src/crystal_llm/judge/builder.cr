# ported from lib/ruby_llm/judge/builder.rb @ ruby_llm 2.3.0
require "json"

module CrystalLLM
  class Judge
    # Runs a judgment block: each call that names no method declares a field,
    #
    #     customer do
    #       plan "Pro"
    #       previous_contacts 2
    #     end
    #
    # and a call without arguments that names a public method of the judge,
    # such as a declared input, reads it. A block either declares fields or
    # returns its value.
    #
    # Divergences from ruby_llm:
    # - The block's receiver is the builder through `with ... yield`, and
    #   undeclared calls reach it through `method_missing`, so a field is any
    #   name Crystal can call: a Crystal keyword (`class`, `if`) is declared in
    #   a Hash instead. The top-level methods a field might be named after
    #   (`system`, `puts`, `sleep`, ...) are declared as fields, not called;
    #   `raise` and `loop` keep their meaning.
    # - A field given more than one value, or a value and a block, does not
    #   compile (ruby_llm raises ArgumentError). Named arguments are one Hash
    #   value, as in Ruby.
    # - A Proc given as a value is called without a receiver when the
    #   judgment resolves it, so it returns its value rather than declaring
    #   fields.
    #
    # :nodoc:
    class Builder(J)
      @data = {} of String => Data::Value

      def initialize(@scope : J)
      end

      # Runs the block given with this builder as its receiver (and its
      # argument), and returns what it declares or returns.
      def self.build(scope : J, &) : Data::Value
        builder = new(scope)
        result = with builder yield builder
        builder.finish(result)
      end

      # :nodoc:
      def finish(result) : Data::Value
        return Data.copy(result) if @data.empty?

        unless result.nil? || (result.is_a?(Builder) && result.same?(self))
          raise ArgumentError.new("A judgment block must declare fields or return a value, not both")
        end

        Data.copy(@data)
      end

      # :nodoc:
      def field(name : String, value) : self
        raise ArgumentError.new("Duplicate judgment field: #{name}") if @data.has_key?(name)

        @data[name] = Data.copy(value)
        self
      end

      # :nodoc:
      def field_value(name : String, value : Data::Value) : self
        raise ArgumentError.new("Duplicate judgment field: #{name}") if @data.has_key?(name)

        @data[name] = value
        self
      end

      # :nodoc:
      def scope : J
        @scope
      end

      # The top-level methods a field may be named after, declared here so
      # that the block declares the field instead of calling them.
      {% for name in %w[system puts print p pp printf sprintf gets sleep rand exit abort caller at_exit] %}
        # :nodoc:
        def {{ name.id }}(value) : self
          field({{ name }}, value)
        end

        # :nodoc:
        def {{ name.id }} : self
          field({{ name }}, nil)
        end

        # :nodoc:
        def {{ name.id }}(&) : self
          nested = Builder(J).new(@scope)
          result = with nested yield nested
          field_value({{ name }}, nested.finish(result))
        end
      {% end %}

      macro method_missing(call)
        {% if call.args.size > 1 || (!call.args.empty? && call.block) || (call.named_args && (call.block || !call.args.empty?)) %}
          {% raise "#{call.name} accepts one value or a block" %}
        {% elsif call.block %}
          %nested = ::CrystalLLM::Judge::Builder(J).new(@scope)
          %result = with %nested yield %nested
          field_value({{ call.name.stringify }}, %nested.finish(%result))
        {% elsif call.named_args %}
          field({{ call.name.stringify }}, { {{ call.named_args.map { |arg| "#{arg.name}: #{arg.value}".id }.splat }} })
        {% elsif call.args.empty? %}
          %scope = @scope
          if %scope.responds_to?(:{{ call.name.id }})
            %scope.{{ call.name.id }}
          else
            field({{ call.name.stringify }}, nil)
          end
        {% else %}
          field({{ call.name.stringify }}, {{ call.args.first }})
        {% end %}
      end
    end
  end
end
