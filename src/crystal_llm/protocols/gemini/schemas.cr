# ported from lib/ruby_llm/protocols/gemini/schemas.rb @ ruby_llm 2.3.0
require "json"

module CrystalLLM
  module Protocols
    class Gemini < Protocol
      # JSON Schemas as Gemini accepts them. Gemini refuses a schema nested
      # more than 32 levels deep with a bare "Request contains an invalid
      # argument", so a deeper one goes with its deep subschemas moved into
      # $defs and referenced from where they were, which describes the same
      # values in fewer levels.
      module Schemas
        extend self

        MAX_DEPTH       = 32
        HOIST_DEPTH     = 16
        DEFINITION_KEYS = %w[$defs definitions]
        SCHEMA_MAPS     = %w[properties patternProperties dependentSchemas $defs definitions]
        SCHEMA_LISTS    = %w[anyOf oneOf allOf prefixItems]
        SCHEMA_VALUES   = %w[items additionalProperties additionalItems unevaluatedProperties unevaluatedItems
          not if then else contains propertyNames]

        def render_schema(schema : Hash(String, JSON::Any)) : Hash(String, JSON::Any)
          return schema unless nesting(schema) > MAX_DEPTH

          movable?(schema) ? Hoisting.new(schema).schema : schema
        end

        def movable?(schema : Hash(String, JSON::Any)) : Bool
          references_only_definitions?(schema) && !identified?(schema.reject("$id"))
        end

        def nesting(value : JSON::Any | Hash(String, JSON::Any)) : Int32
          case raw = value.is_a?(JSON::Any) ? value.raw : value
          when Hash  then 1 + (raw.each_value.max_of? { |child| nesting(child) } || 0)
          when Array then 1 + (raw.max_of? { |child| nesting(child) } || 0)
          else            0
          end
        end

        # A reference into the schema's own structure, such as
        # "#/properties/address", would point at a subschema that moved.
        def references_only_definitions?(value : JSON::Any | Hash(String, JSON::Any)) : Bool
          case raw = value.is_a?(JSON::Any) ? value.raw : value
          when Hash
            raw.all? do |key, child|
              key == "$ref" ? definition_reference?(child) : references_only_definitions?(child)
            end
          when Array then raw.all? { |child| references_only_definitions?(child) }
          else            true
          end
        end

        # Only a whole definition, since a pointer into one could pass
        # through a subschema that moved.
        def definition_reference?(reference : JSON::Any) : Bool
          text = reference.as_s?
          return true if text.nil? || !text.starts_with?('#')

          DEFINITION_KEYS.any? { |key| text.matches?(/\A#\/#{Regex.escape(key)}\/[^\/]+\z/) }
        end

        # A nested $id starts a resource of its own, whose references
        # resolve against it rather than the root.
        def identified?(value : JSON::Any | Hash(String, JSON::Any)) : Bool
          case raw = value.is_a?(JSON::Any) ? value.raw : value
          when Hash  then raw.has_key?("$id") || raw.each_value.any? { |child| identified?(child) }
          when Array then raw.any? { |child| identified?(child) }
          else            false
          end
        end

        # Rewrites one schema, moving each subschema at HOIST_DEPTH or
        # deeper into the root's definitions.
        class Hoisting
          getter schema : Hash(String, JSON::Any)

          @key : String
          @definitions : Hash(String, JSON::Any)
          @count = 0

          def initialize(schema : Hash(String, JSON::Any))
            @key = DEFINITION_KEYS.find { |key| schema[key]?.try(&.as_h?) } || "$defs"
            @definitions = schema[@key]?.try(&.as_h?).try(&.dup) || {} of String => JSON::Any
            @schema = {} of String => JSON::Any
            @definitions.keys.each { |name| @definitions[name] = rewrite(@definitions[name], 3) }
            @schema = rewrite_hash(schema.reject(@key), 1).merge({@key => JSON::Any.new(@definitions)})
          end

          private def rewrite(schema : JSON::Any, depth : Int32) : JSON::Any
            hash = schema.as_h?
            return schema unless hash
            return hoist(schema) if depth >= HOIST_DEPTH

            JSON::Any.new(rewrite_hash(hash, depth))
          end

          private def rewrite_hash(schema : Hash(String, JSON::Any), depth : Int32) : Hash(String, JSON::Any)
            schema.to_h { |key, value| {key, rewrite_value(key, value, depth)} }
          end

          private def rewrite_value(key : String, value : JSON::Any, depth : Int32) : JSON::Any
            if SCHEMA_MAPS.includes?(key)
              map = value.as_h?
              return value unless map

              JSON::Any.new(map.transform_values { |child| rewrite(child, depth + 2) })
            elsif SCHEMA_LISTS.includes?(key)
              list = value.as_a?
              return value unless list

              JSON::Any.new(list.map { |child| rewrite(child, depth + 2) })
            elsif SCHEMA_VALUES.includes?(key)
              rewrite(value, depth + 1)
            else
              value
            end
          end

          private def hoist(schema : JSON::Any) : JSON::Any
            name = next_name
            @definitions[name] = rewrite(schema, 3)
            JSON::Any.new({"$ref" => JSON::Any.new("#/#{@key}/#{name}")})
          end

          private def next_name : String
            loop do
              @count += 1
              name = "nested#{@count}"
              return name unless @definitions.has_key?(name)
            end
          end
        end
      end
    end
  end
end
