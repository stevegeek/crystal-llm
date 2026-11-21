# Crystal-only support file (no ruby_llm counterpart).
#
# ruby_llm reads registry and wire data out of plain Ruby Hashes, leaning on
# `Integer(value, exception: false)`, `Array(value)`, `to_s`, and truthiness.
# The port keeps that data as `JSON::Any`, and these helpers are the typed
# equivalents of those coercions.
require "json"

module CrystalLLM
  module Support
    # :nodoc:
    module JSONValue
      extend self

      # A JSON null reads as absent, like Ruby's nil.
      def presence(value : JSON::Any?) : JSON::Any?
        value unless value.nil? || value.raw.nil?
      end

      # Ruby's `Integer(value, exception: false)`.
      def integer?(value : JSON::Any?) : Int64?
        case raw = value.try(&.raw)
        when Int64   then raw
        when Float64 then raw.finite? ? raw.to_i64 : nil
        when String  then raw.strip.to_i64?(underscore: true)
        end
      end

      def float?(value : JSON::Any?) : Float64?
        case raw = value.try(&.raw)
        when Int64   then raw.to_f64
        when Float64 then raw
        end
      end

      # Ruby's `value&.to_s`.
      def string?(value : JSON::Any?) : String?
        case raw = value.try(&.raw)
        when Nil    then nil
        when String then raw
        else             raw.to_s
        end
      end

      # Ruby's `Array(value).map(&:to_s)`: null is empty, a scalar is one element.
      def strings(value : JSON::Any?) : Array(String)
        case raw = value.try(&.raw)
        when Nil   then [] of String
        when Array then raw.compact_map { |item| string?(item) }
        else            [raw.to_s]
        end
      end

      def hash?(value : JSON::Any?) : Hash(String, JSON::Any)?
        value.try(&.as_h?)
      end

      # Ruby's `Hash#dig` over wire data: follows String keys through objects
      # and integer indexes through arrays, and is nil as soon as a step is
      # missing, JSON null, or not a container (`JSON::Any#dig?` raises on the
      # last).
      #
      #     JSONValue.dig?(data, "choices", 0, "message")
      def dig?(value : JSON::Any | Hash(String, JSON::Any) | Nil, *path : String | Int) : JSON::Any?
        current : JSON::Any? = value.is_a?(Hash) ? JSON::Any.new(value) : value
        path.each do |step|
          return nil unless current

          current = case step
                    in String then current.as_h?.try(&.[step]?)
                    in Int    then current.as_a?.try(&.[step]?)
                    end
        end
        presence(current)
      end

      # Ruby truthiness: everything but nil and false.
      def truthy?(value : JSON::Any?) : Bool
        raw = value.try(&.raw)
        !raw.nil? && raw != false
      end

      def from(values : Array(String)) : JSON::Any
        JSON::Any.new(values.map { |item| JSON::Any.new(item) })
      end

      def from(value : Hash(String, JSON::Any)) : JSON::Any
        JSON::Any.new(value)
      end

      def from(value : String | Int64 | Float64 | Bool | Nil) : JSON::Any
        JSON::Any.new(value)
      end

      def from(value : Int32) : JSON::Any
        JSON::Any.new(value.to_i64)
      end

      def from(value : JSON::Any) : JSON::Any
        value
      end

      # Builds a JSON object from keyword arguments, converting every value
      # with `any`. The terse way to write a payload:
      #
      #     JSONValue.object(model: "m", stream: true, messages: [{role: "user", content: "Hi"}])
      #
      # A key that is not an identifier is given as a String-keyed Hash to
      # `any` instead, or assigned afterwards.
      def object(**fields) : Hash(String, JSON::Any)
        hash = {} of String => JSON::Any
        fields.each { |key, value| hash[key.to_s] = any(value) }
        hash
      end

      # Converts a Crystal value into a `JSON::Any`, recursively: a
      # NamedTuple or Hash becomes an object (keys by `to_s`), an Array or
      # Tuple an array, a Symbol a String, any integer an Int64, and any float
      # a Float64. A `JSON::Any` is kept as it is.
      def any(value : JSON::Any) : JSON::Any
        value
      end

      # :ditto:
      def any(value : String | Bool | Nil | Int64 | Float64) : JSON::Any
        JSON::Any.new(value)
      end

      # :ditto:
      def any(value : Symbol) : JSON::Any
        JSON::Any.new(value.to_s)
      end

      # :ditto:
      def any(value : Int) : JSON::Any
        JSON::Any.new(value.to_i64)
      end

      # :ditto:
      def any(value : Float) : JSON::Any
        JSON::Any.new(value.to_f64)
      end

      # :ditto:
      def any(value : Array | Tuple) : JSON::Any
        list = [] of JSON::Any
        value.each { |item| list << any(item) }
        JSON::Any.new(list)
      end

      # :ditto:
      def any(value : Hash) : JSON::Any
        hash = {} of String => JSON::Any
        value.each { |key, item| hash[key.to_s] = any(item) }
        JSON::Any.new(hash)
      end

      # :ditto:
      def any(value : NamedTuple) : JSON::Any
        hash = {} of String => JSON::Any
        value.each { |key, item| hash[key.to_s] = any(item) }
        JSON::Any.new(hash)
      end

      # Ruby's `Hash#compact`: a copy of *hash* without the keys whose value
      # is JSON null. Nested objects are left alone.
      def compact(hash : Hash(String, JSON::Any)) : Hash(String, JSON::Any)
        hash.reject { |_, value| value.raw.nil? }
      end
    end
  end
end
