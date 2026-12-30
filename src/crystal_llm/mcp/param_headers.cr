# ported from lib/ruby_llm/mcp/param_headers.rb @ ruby_llm 2.3.0
require "json"

module CrystalLLM
  class MCP
    # Mirrors tool arguments marked with `x-mcp-header` into Mcp-Param-* HTTP
    # headers, as 2026-07-28 requires, so intermediaries can route on them.
    # Tools that declare invalid headers are left out entirely.
    #
    # :nodoc:
    module ParamHeaders
      TOKEN         = /\A[!#$%&'*+\-.^_`|~0-9A-Za-z]+\z/
      TYPES         = %w[string integer boolean]
      SCHEMA_MAPS   = %w[$defs definitions patternProperties dependentSchemas dependencies]
      SCHEMA_VALUES = %w[
        items prefixItems additionalItems contains additionalProperties unevaluatedItems unevaluatedProperties
        propertyNames allOf anyOf oneOf not if then else contentSchema
      ]

      # A declaration: the path of the argument (nil where no argument can
      # reach it), the header it names, and the schema that declares it.
      alias Declaration = {Array(String)?, JSON::Any, Hash(String, JSON::Any)}

      def self.valid?(definition : Hash(String, JSON::Any), kind : String = "tool") : Bool
        declared = declarations(definition)
        names = declared.map { |_, header, _| (header.as_s? || header.to_s).downcase }
        valid = declared.all? { |path, header, schema| valid_declaration?(path, header, schema) }
        return true if valid && names.uniq.size == names.size

        name = definition["name"]?.try { |value| value.as_s? || value.to_s }
        CrystalLLM.logger.warn { "Ignoring MCP #{kind} #{name}: it declares invalid x-mcp-header values" }
        false
      end

      def self.for(definition : Hash(String, JSON::Any), arguments : Hash(String, JSON::Any)) : Hash(String, String)
        headers = {} of String => String
        declarations(definition).each do |path, header, _|
          next unless path

          value = argument_at(arguments, path)
          next if value.nil? || value.raw.nil?

          headers[header.as_s? || header.to_s] = value.as_s? || value.raw.to_s
        end
        headers
      end

      def self.declarations(definition : Hash(String, JSON::Any)) : Array(Declaration)
        schema_declarations(definition["inputSchema"]?, [] of String)
      end

      def self.valid_declaration?(path : Array(String)?, header : JSON::Any, schema : Hash(String, JSON::Any)) : Bool
        name = header.as_s?
        !path.nil? && !path.empty? && !name.nil? && name.matches?(TOKEN) &&
          TYPES.includes?(Support::JSONValue.string?(schema["type"]?))
      end

      def self.schema_declarations(schema : JSON::Any?, path : Array(String)?) : Array(Declaration)
        hash = schema.try(&.as_h?)
        return [] of Declaration unless hash

        declared = [] of Declaration
        declared << {path, hash["x-mcp-header"], hash} if hash.has_key?("x-mcp-header")
        declared + property_declarations(hash["properties"]?, path) +
          unreachable_schemas(hash).flat_map { |child| schema_declarations(child, nil) }
      end

      def self.property_declarations(properties : JSON::Any?, path : Array(String)?) : Array(Declaration)
        hash = properties.try(&.as_h?)
        return [] of Declaration unless hash

        hash.flat_map do |property, child|
          schema_declarations(child, path.try { |parent| parent + [property] })
        end
      end

      def self.unreachable_schemas(schema : Hash(String, JSON::Any)) : Array(JSON::Any)
        schema.flat_map do |keyword, children|
          if SCHEMA_MAPS.includes?(keyword)
            children.as_h?.try(&.values) || [] of JSON::Any
          elsif SCHEMA_VALUES.includes?(keyword)
            children.as_a? || [children]
          else
            [] of JSON::Any
          end
        end
      end

      def self.argument_at(arguments : Hash(String, JSON::Any), path : Array(String)) : JSON::Any?
        value = JSON::Any.new(arguments)
        path.each do |property|
          hash = value.as_h? || return nil
          value = hash[property]? || return nil
        end
        value
      end
    end
  end
end
