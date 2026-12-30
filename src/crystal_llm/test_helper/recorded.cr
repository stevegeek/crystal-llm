# Crystal-only support file (no ruby_llm counterpart).
#
# A ruby_llm `TestHelper::Request` holds what the operation was given as Ruby
# objects of any class. Each input and option has a type of its own in
# Crystal, so a Request holds them in a `Recorded`, which keeps the type.
module CrystalLLM
  module TestHelper
    # An input or an option of a `Request`, kept with its own type.
    #
    #     request.input.should eq("Crystal")                  # compares the value
    #     request.input.value(Array(Message)).last.content    # the value, as its type
    #     request.input.value?(String)                        # or nil when it is not one
    abstract class Recorded
      # Wraps *value*. The containers and JSON payloads it holds are copied,
      # so later changes by the caller do not reach it.
      #
      # :nodoc:
      def self.snapshot(value : Recorded) : Recorded
        value
      end

      # :ditto:
      def self.snapshot(value) : Recorded
        wrap(copy(value))
      end

      private def self.wrap(value : T) : Recorded forall T
        Of(T).new(value)
      end

      private def self.copy(value : JSON::Any | Hash(String, JSON::Any))
        Support::Utils.deep_dup(value)
      end

      private def self.copy(value : Array | Hash)
        value.dup
      end

      private def self.copy(value)
        value
      end

      # A `Recorded` typed `T`.
      #
      # :nodoc:
      class Of(T) < Recorded
        def initialize(@value : T)
        end

        def value(type : U.class) : U forall U
          cast = @value.as?(U)
          return cast.as(U) unless cast.nil?

          {% if U.nilable? %}
            return nil if @value.nil?
          {% end %}
          raise TypeCastError.new("The value is a #{@value.class}, not #{U}")
        end

        def value?(type : U.class) : U? forall U
          @value.as?(U)
        end

        def ==(other : Recorded) : Bool
          other.equal_value?(@value)
        end

        def ==(other) : Bool
          equal_value?(other)
        end

        # :nodoc:
        def equal_value?(other) : Bool
          @value == other
        end

        # Returns whether *expected* matches the value with `===`. A Symbol
        # matches its String, and a Proc or a Range only a value of the type
        # it takes.
        #
        # :nodoc:
        def matches?(expected : Symbol) : Bool
          @value == expected.to_s
        end

        # :ditto:
        def matches?(expected : Proc(U, R)) : Bool forall U, R
          value = @value
          value.is_a?(U) && !!expected.call(value)
        end

        # :ditto:
        def matches?(expected : Range(B, E)) : Bool forall B, E
          value = @value
          {% if B <= Number %}
            value.is_a?(Number) && expected.includes?(value)
          {% else %}
            value.is_a?(B) && expected.includes?(value)
          {% end %}
        end

        # :ditto:
        def matches?(expected) : Bool
          expected === @value
        end

        def to_s(io : IO) : Nil
          @value.to_s(io)
        end

        def inspect(io : IO) : Nil
          @value.inspect(io)
        end
      end
    end
  end
end
