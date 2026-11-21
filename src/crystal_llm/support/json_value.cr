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
    end
  end
end
