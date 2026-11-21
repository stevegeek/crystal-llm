# Crystal-only support file (no ruby_llm counterpart).
#
# ruby_llm keeps what `Evaluation#perform` returned as the Ruby object
# itself (`Trial#result`, `Trial#output`). A Crystal trial cannot hold a value
# of every type an application returns, so it holds the value in a
# `Returned`: the value keeps its type, and the reader that wants it names
# the type.
module CrystalLLM
  class Evaluation
    # A value `Evaluation#perform` returned, or the output taken from it,
    # kept with its own type.
    #
    #     trial.result.should eq("HELLO")       # compares the value
    #     trial.result.try(&.value(Chat))       # the value, as a Chat
    #     trial.result.try(&.value?(Chat))      # or nil when it is not one
    #
    # Inside the evaluation, `#result` and `#output` return the value with the
    # type `perform` declares; a `Returned` is what a Trial keeps.
    abstract class Returned
      # Wraps *value*.
      def self.of(value : T) : Returned forall T
        Of(T).new(value)
      end

      # The value of a `Returned`, typed `T`.
      #
      # :nodoc:
      class Of(T) < Returned
        def initialize(@value : T)
        end

        def value(type : U.class) : U forall U
          {% if U == NoReturn %}
            # A perform that never returns has no value to read.
            raise TypeCastError.new("The returned value is a #{@value.class}, not NoReturn")
          {% end %}
          cast = @value.as?(U)
          return cast.as(U) unless cast.nil?

          {% if U.nilable? %}
            return nil if @value.nil?
          {% end %}
          raise TypeCastError.new("The returned value is a #{@value.class}, not #{U}")
        end

        def value?(type : U.class) : U? forall U
          {% if U == NoReturn %}
            return nil
          {% end %}
          @value.as?(U)
        end

        def ==(other : Returned) : Bool
          other.equal_value?(@value)
        end

        def ==(other) : Bool
          @value == other
        end

        # :nodoc:
        def equal_value?(other) : Bool
          @value == other
        end

        def to_s(io : IO) : Nil
          @value.to_s(io)
        end

        def inspect(io : IO) : Nil
          @value.inspect(io)
        end

        def hash(hasher)
          @value.hash(hasher)
        end
      end
    end
  end
end
