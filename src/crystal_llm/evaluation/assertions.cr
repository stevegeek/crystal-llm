# ported from lib/ruby_llm/evaluation/assertions.rb @ ruby_llm 2.3.0
require "json"

module CrystalLLM
  class Evaluation
    # The assertions an evaluation's `#assertions` calls, counted as they
    # run.
    #
    # Divergence from ruby_llm: ruby_llm lends the evaluation Minitest's
    # assertions (`Minitest::Assertions`, loaded on first use). Crystal has
    # no Minitest, and the standard library's `spec` cannot be loaded by an
    # application outside its specs, so the family is implemented here with
    # Minitest's names, arguments, counts, and messages: `assert`,
    # `refute`, `assert_equal`, `refute_equal`, `assert_nil`, `refute_nil`,
    # `assert_empty`, `refute_empty`, `assert_includes`, `refute_includes`,
    # `assert_match`, `refute_match`, `assert_kind_of`, `refute_kind_of`,
    # `assert_instance_of`, `refute_instance_of`, `assert_in_delta`,
    # `refute_in_delta`, `assert_same`, `refute_same`, `assert_raises`,
    # `flunk`, and `pass`. The checks that need Ruby's runtime method
    # lookup (`assert_respond_to`, `assert_predicate`, `assert_operator`,
    # `assert_send`) and `skip` are not ported. A failure is an
    # `Assertions::Failure` (ruby_llm: `Minitest::Assertion`). A `JSON::Any`
    # argument is compared and inspected as the value it holds, as Ruby's
    # parsed JSON is.
    #
    # :nodoc:
    class Assertions
      # The names of the assertion methods an evaluation delegates here.
      METHODS = %w[
        assert refute assert_equal refute_equal assert_nil refute_nil assert_empty refute_empty
        assert_includes refute_includes assert_match refute_match assert_kind_of refute_kind_of
        assert_instance_of refute_instance_of assert_in_delta refute_in_delta assert_same refute_same
        assert_raises flunk pass
      ]

      # A failed assertion.
      class Failure < Exception
      end

      # Returns the number of assertions made.
      property assertions : Int32 = 0

      # Returns whether *error* is an assertion failure.
      def self.failure?(error : Exception) : Bool
        error.is_a?(Failure)
      end

      # Fails unless *test* is truthy.
      def assert(test, message : String? = nil) : Bool
        self.assertions += 1
        raise Failure.new(message || "Expected #{pp(test)} to be truthy.") unless plain(test)
        true
      end

      # Fails if *test* is truthy.
      def refute(test, message : String? = nil) : Bool
        self.assertions += 1
        raise Failure.new(message || "Expected #{pp(test)} to not be truthy.") if plain(test)
        true
      end

      # Fails unless `expected == actual`.
      def assert_equal(expected, actual, message : String? = nil) : Bool
        assert(equal?(expected, actual), message(message) { "Expected: #{pp(expected)}\n  Actual: #{pp(actual)}" })
      end

      # Fails if `expected == actual`.
      def refute_equal(expected, actual, message : String? = nil) : Bool
        refute(equal?(expected, actual),
          message(message) { "Expected #{pp(actual)} to not be equal to #{pp(expected)}." })
      end

      # Fails unless *object* is nil.
      def assert_nil(object, message : String? = nil) : Bool
        assert(plain(object).nil?, message(message) { "Expected #{pp(object)} to be nil." })
      end

      # Fails if *object* is nil.
      def refute_nil(object, message : String? = nil) : Bool
        refute(plain(object).nil?, message(message) { "Expected #{pp(object)} to not be nil." })
      end

      # Fails unless *object* is empty.
      def assert_empty(object, message : String? = nil) : Bool
        assert(empty?(object), message(message) { "Expected #{pp(object)} to be empty" })
      end

      # Fails if *object* is empty.
      def refute_empty(object, message : String? = nil) : Bool
        refute(empty?(object), message(message) { "Expected #{pp(object)} to not be empty" })
      end

      # Fails unless *collection* includes *object*.
      def assert_includes(collection, object, message : String? = nil) : Bool
        assert(includes?(collection, object),
          message(message) { "Expected #{pp(collection)} to include #{pp(object)}." })
      end

      # Fails if *collection* includes *object*.
      def refute_includes(collection, object, message : String? = nil) : Bool
        refute(includes?(collection, object),
          message(message) { "Expected #{pp(collection)} to not include #{pp(object)}." })
      end

      # Fails unless *matcher* (a Regex, or a String matched literally)
      # matches *object*. Returns the match.
      def assert_match(matcher : Regex | String, object, message : String? = nil) : Regex::MatchData
        self.assertions += 1
        match = match(matcher, object)
        assert(match, message(message) { "Expected #{pp(matcher)} to match #{pp(object)}." })
        match.not_nil!
      end

      # Fails if *matcher* matches *object*.
      def refute_match(matcher : Regex | String, object, message : String? = nil) : Bool
        self.assertions += 1
        refute(match(matcher, object), message(message) { "Expected #{pp(matcher)} to not match #{pp(object)}." })
      end

      # Fails unless *object* is a *type* or one of its subtypes.
      def assert_kind_of(type : T.class, object, message : String? = nil) : Bool forall T
        value = plain(object)
        assert(value.is_a?(T), message(message) { "Expected #{pp(object)} to be a kind of #{T}, not #{value.class}." })
      end

      # Fails if *object* is a *type* or one of its subtypes.
      def refute_kind_of(type : T.class, object, message : String? = nil) : Bool forall T
        refute(plain(object).is_a?(T), message(message) { "Expected #{pp(object)} to not be a kind of #{T}." })
      end

      # Fails unless *object*'s class is exactly *type*.
      def assert_instance_of(type : Class, object, message : String? = nil) : Bool
        value = plain(object)
        assert(value.class == type,
          message(message) { "Expected #{pp(object)} to be an instance of #{type}, not #{value.class}." })
      end

      # Fails if *object*'s class is exactly *type*.
      def refute_instance_of(type : Class, object, message : String? = nil) : Bool
        refute(plain(object).class == type, message(message) { "Expected #{pp(object)} to not be an instance of #{type}." })
      end

      # Fails unless *expected* and *actual* differ by at most *delta*.
      def assert_in_delta(expected, actual, delta = 0.001, message : String? = nil) : Bool
        difference = (number(expected) - number(actual)).abs
        assert(delta >= difference, message(message) {
          "Expected |#{pp(expected)} - #{pp(actual)}| (#{difference}) to be <= #{delta}."
        })
      end

      # Fails if *expected* and *actual* differ by at most *delta*.
      def refute_in_delta(expected, actual, delta = 0.001, message : String? = nil) : Bool
        difference = (number(expected) - number(actual)).abs
        refute(delta >= difference, message(message) {
          "Expected |#{pp(expected)} - #{pp(actual)}| (#{difference}) to not be <= #{delta}."
        })
      end

      # Fails unless *expected* and *actual* are the same object.
      def assert_same(expected, actual, message : String? = nil) : Bool
        assert(same?(expected, actual), message(message) {
          "Expected #{pp(actual)} (oid=#{actual.object_id}) to be the same as #{pp(expected)} (oid=#{expected.object_id})."
        })
      end

      # Fails if *expected* and *actual* are the same object.
      def refute_same(expected, actual, message : String? = nil) : Bool
        refute(same?(expected, actual), message(message) {
          "Expected #{pp(actual)} (oid=#{actual.object_id}) to not be the same as #{pp(expected)} (oid=#{expected.object_id})."
        })
      end

      # Fails unless the block raises a *type* (StandardError's counterpart,
      # `Exception`, by default), and returns the exception.
      def assert_raises(message : String? = nil, &) : Exception
        assert_raises(Exception, message) { yield }
      end

      # :ditto:
      def assert_raises(type : T.class, message : String? = nil, &) : T forall T
        begin
          yield
        rescue error : T
          self.assertions += 1
          return error
        rescue error : Failure
          raise error
        rescue error
          flunk(message(message) { "#{pp(T)} exception expected, not\nClass: <#{error.class}>\nMessage: <#{error.message.inspect}>" })
        end
        flunk(message(message) { "#{T} expected but nothing was raised." })
      end

      # Fails with *message*.
      def flunk(message : String = "Epic Fail!") : NoReturn
        self.assertions += 1
        raise Failure.new(message)
      end

      # Counts an assertion that always passes.
      def pass(_message : String? = nil) : Bool
        assert(true)
      end

      private def message(message : String?, & : -> String) : String
        default = yield
        return default if message.nil? || message.empty?

        "#{message.rstrip('.')}.\n#{default}"
      end

      private def pp(value) : String
        plain(value).inspect
      end

      # The value a JSON::Any holds, which Ruby would have as the value
      # itself.
      private def plain(value : JSON::Any)
        value.raw
      end

      private def plain(value)
        value
      end

      private def equal?(expected : JSON::Any, actual : JSON::Any) : Bool
        equal?(expected.raw, actual.raw)
      end

      private def equal?(expected : JSON::Any, actual) : Bool
        equal?(expected.raw, actual)
      end

      private def equal?(expected, actual : JSON::Any) : Bool
        equal?(expected, actual.raw)
      end

      private def equal?(expected : Array, actual : Array) : Bool
        return false unless expected.size == actual.size

        expected.zip(actual).all? { |(left, right)| equal?(left, right) }
      end

      private def equal?(expected : Hash, actual : Hash) : Bool
        return false unless expected.size == actual.size

        expected.all? do |key, value|
          actual.any? { |other_key, other_value| equal?(key, other_key) && equal?(value, other_value) }
        end
      end

      private def equal?(expected, actual) : Bool
        expected == actual
      end

      private def same?(expected : Reference, actual : Reference) : Bool
        expected.same?(actual)
      end

      private def same?(expected, actual) : Bool
        expected == actual
      end

      private def empty?(object) : Bool
        self.assertions += 1
        empty_value?(plain(object), object)
      end

      private def empty_value?(value : String | Enumerable, object) : Bool
        value.empty?
      end

      private def empty_value?(value, object) : Bool
        raise Failure.new("Expected #{pp(object)} (#{value.class}) to respond to #empty?.")
      end

      private def includes?(collection, object) : Bool
        self.assertions += 1
        includes_value?(plain(collection), plain(object), collection)
      end

      private def includes_value?(value : Hash, item, collection) : Bool
        value.any? { |key, _| equal?(key, item) }
      end

      private def includes_value?(value : String, item : String | Char, collection) : Bool
        value.includes?(item)
      end

      private def includes_value?(value : String, item, collection) : Bool
        raise Failure.new("no implicit conversion of #{item.class} into String")
      end

      private def includes_value?(value : Enumerable, item, collection) : Bool
        value.any? { |element| equal?(element, item) }
      end

      private def includes_value?(value, item, collection) : Bool
        raise Failure.new("Expected #{pp(collection)} (#{value.class}) to respond to #include?.")
      end

      private def match(matcher : Regex | String, object) : Regex::MatchData?
        regex = matcher.is_a?(String) ? Regex.new(Regex.escape(matcher)) : matcher
        text(plain(object)).try { |string| regex.match(string) }
      end

      private def text(value : String) : String?
        value
      end

      private def text(value : Nil) : String?
        nil
      end

      private def text(value) : String?
        value.to_s
      end

      private def number(value) : Float64
        number_value(plain(value), value)
      end

      private def number_value(value : Number, original) : Float64
        value.to_f64
      end

      private def number_value(value, original) : Float64
        raise Failure.new("Expected #{pp(original)} to be a number.")
      end
    end
  end
end
