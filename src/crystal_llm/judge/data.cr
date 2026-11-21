# ported from lib/ruby_llm/judge/data.rb @ ruby_llm 2.2.3
require "json"

module CrystalLLM
  class Judge
    # Copies judgment data: what a judgment sends, its questions'
    # instructions and criteria, and a score's levels. Only JSON-compatible
    # values pass, so nothing is sent as the text of an object.
    #
    # Divergences from ruby_llm:
    # - A copy is a `JSON::Any` (ruby_llm deep-freezes the Ruby values), so
    #   Symbols become Strings and integers `Int64`. Keys are Strings: the
    #   keys `true` and `false` become "true" and "false".
    # - A Proc or block is a `Deferred` until a judgment resolves it, and so
    #   is a Hash or Array holding one. `copy` with a scope is ruby_llm's
    #   `copy(value, &resolver)` with `Builder.resolve` as the resolver.
    #
    # :nodoc:
    module Data
      # What a declaration holds: a copied value, or one a judgment resolves.
      alias Value = JSON::Any | Deferred

      # A value that waits for a judgment: given the judge, it returns the
      # value (which may itself wait again).
      class Deferred
        def initialize(&@resolver : Judge -> Value)
        end

        def call(scope : Judge) : Value
          @resolver.call(scope)
        end
      end

      def self.copy(value : JSON::Any) : Value
        case raw = value.raw
        when Hash  then copy_hash(raw)
        when Array then copy(raw)
        when Float64
          raise ArgumentError.new("Judgment data must contain finite numbers") unless raw.finite?

          value
        else
          value
        end
      end

      def self.copy(value : Deferred) : Value
        value
      end

      # A Proc without arguments resolves when the judgment does, to what it
      # returns.
      def self.copy(value : Proc(T)) : Value forall T
        Deferred.new { |_scope| copy(value.call) }
      end

      def self.copy(value : Hash) : Value
        copy_hash(value)
      end

      def self.copy(value : NamedTuple) : Value
        copy_hash(value.to_h)
      end

      def self.copy(value : Array | Tuple) : Value
        items = value.map { |item| copy(item).as(Value) }.to_a
        return JSON::Any.new(items.map(&.as(JSON::Any))) if items.all?(JSON::Any)

        Deferred.new { |scope| JSON::Any.new(items.map { |item| resolve(item, scope) }) }
      end

      def self.copy(value : String) : Value
        JSON::Any.new(value)
      end

      def self.copy(value : Symbol) : Value
        JSON::Any.new(value.to_s)
      end

      def self.copy(value : Float) : Value
        raise ArgumentError.new("Judgment data must contain finite numbers") unless value.finite?

        JSON::Any.new(value.to_f64)
      end

      def self.copy(value : Int) : Value
        JSON::Any.new(value.to_i64)
      end

      def self.copy(value : Bool | Nil) : Value
        JSON::Any.new(value)
      end

      def self.copy(value) : Value
        raise ArgumentError.new("Unsupported judgment data: #{value.class}; pass JSON-compatible values")
      end

      # Copies *value* and resolves what waits in it against *scope*, once.
      def self.copy(value, scope : Judge) : JSON::Any
        resolve(copy(value), scope)
      end

      # Resolves what waits in *value* against *scope*.
      def self.resolve(value : Value, scope : Judge) : JSON::Any
        case value
        in Deferred  then resolve(value.call(scope), scope)
        in JSON::Any then value
        end
      end

      # Returns *value* when nothing in it waits, and raises ArgumentError
      # when something does.
      def self.resolved(value : Value) : JSON::Any
        value.as?(JSON::Any) || raise ArgumentError.new("Judgment data must not contain unresolved blocks or Procs")
      end

      private def self.copy_hash(value : Hash) : Value
        seen = Set(String).new
        entries = {} of String => Value
        value.each do |key, item|
          name = key.to_s
          unless key.is_a?(String) || key.is_a?(Symbol) || key.is_a?(Bool)
            raise ArgumentError.new("Judgment data keys must be Strings, Symbols, or booleans")
          end
          raise ArgumentError.new("Duplicate judgment key: #{name}") unless seen.add?(name)

          entries[name] = copy(item)
        end
        if entries.each_value.all?(JSON::Any)
          return JSON::Any.new(entries.transform_values(&.as(JSON::Any)))
        end

        Deferred.new { |scope| JSON::Any.new(entries.transform_values { |item| resolve(item, scope) }) }
      end

      # Whether *value* can describe a question or an option: text, a Hash,
      # an Array, or nil.
      def self.description?(value : Value) : Bool
        return false unless value.is_a?(JSON::Any)

        raw = value.raw
        raw.nil? || raw.is_a?(String) || raw.is_a?(Hash) || raw.is_a?(Array)
      end
    end
  end
end
