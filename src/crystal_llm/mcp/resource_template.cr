# ported from lib/ruby_llm/mcp/resource_template.rb @ ruby_llm 2.3.0
require "json"
require "uri"

module CrystalLLM
  class MCP
    # A family of resources on an MCP server, named by a URI template.
    #
    #     template = files.resource_templates.first
    #     template.uri                     # => "file:///{path}"
    #     template.suggest(path: "app/mo") # => ["app/models/"]
    #     files.resource(template.uri, path: "Gemfile")
    class ResourceTemplate
      include Support::Inspectable

      private OPERATORS = {
        "" => {",", false}, "+" => {",", true}, "#" => {",", true}, "/" => {"/", false},
        "." => {".", false}, ";" => {";", false}, "?" => {"&", false}, "&" => {"&", false},
      }
      private NAMED_OPERATORS = %w[? & ;]

      # The URI template, such as `"file:///{path}"`.
      getter uri : String?

      # The template's name.
      getter name : String?

      # A human-readable title, or nil.
      getter title : String?

      # What the resources are, or nil.
      getter description : String?

      # The MIME type of the resources, or nil.
      getter mime_type : String?

      # Expands *template* with *variables* (RFC 6570, levels 1 to 4). A
      # variable's value is a String, or an Array of them.
      #
      # :nodoc:
      def self.expand(template : String, variables : Hash(String, JSON::Any)) : String
        template.gsub(/\{([+#.\/;?&]?)([^{}]+)\}|[^\x00-\x7F]+/) do |literal, match|
          names = match[2]? || next URI.encode_path_segment(literal)

          expand_expression(match[1], names.split(','), variables)
        end
      end

      # :nodoc:
      def self.expand_expression(operator : String, specs : Array(String), variables : Hash(String, JSON::Any)) : String
        separator, reserved = OPERATORS[operator]
        values = specs.compact_map { |spec| expand_variable(spec, operator, separator, reserved, variables) }
        return "" if values.empty?

        prefix = ["", "+"].includes?(operator) ? "" : operator
        "#{prefix}#{values.join(separator)}"
      end

      # Expands one variable with its prefix (`:3`) and explode (`*`)
      # modifiers. Array values join with the operator's separator when
      # exploded and with commas otherwise.
      #
      # :nodoc:
      def self.expand_variable(spec : String, operator : String, separator : String, reserved : Bool,
                               variables : Hash(String, JSON::Any)) : String?
        explode = spec.ends_with?('*')
        parts = spec.rchop('*').split(':', 2)
        name, length = parts[0], parts[1]?
        values = listed(variables[name]?)
        return if values.empty?

        parts = values.map { |part| encode(length ? part[0, length.to_i? || 0] : part, reserved) }
        parts = [parts.join(',')] unless explode
        parts = parts.map { |part| name_value(name, part, operator) } if NAMED_OPERATORS.includes?(operator)
        parts.join(separator)
      end

      # :nodoc:
      def self.name_value(name : String, value : String, operator : String) : String
        operator == ";" && value.empty? ? name : "#{name}=#{value}"
      end

      # :nodoc:
      def self.encode(value : String, reserved : Bool) : String
        pattern = reserved ? /[^A-Za-z0-9\-._~:\/?#\[\]@!$&'()*+,;=%]|%(?![0-9A-Fa-f]{2})/ : /[^A-Za-z0-9\-._~]/
        value.gsub(pattern) { |char| char.to_slice.join { |byte| "%%%02X" % byte } }
      end

      # Ruby's `Array(value)`, with each value as its String.
      private def self.listed(value : JSON::Any?) : Array(String)
        return [] of String if value.nil? || value.raw.nil?

        items = value.as_a? || [value]
        items.compact_map do |item|
          case raw = item.raw
          when Nil    then nil
          when String then raw
          else             raw.to_s
          end
        end
      end

      # :nodoc:
      def initialize(@mcp : MCP, data : Hash(String, JSON::Any))
        @uri = Support::JSONValue.string?(data["uriTemplate"]?)
        @name = Support::JSONValue.string?(data["name"]?)
        @title = Support::JSONValue.string?(data["title"]?)
        @description = Support::JSONValue.string?(data["description"]?)
        @mime_type = Support::JSONValue.string?(data["mimeType"]?)
      end

      # Asks the server to complete a variable's partial value. Pass one
      # variable to complete and any others that are already filled in.
      # Returns an Array of suggested values.
      #
      #     template.suggest(path: "app/mo") # => ["app/models/"]
      def suggest(**variables) : Array(String)
        @mcp.suggest({"type" => JSON::Any.new("ref/resource"), "uri" => JSON::Any.new(uri)},
          MCP.string_values(**variables))
      end

      private def inspect_attributes
        {uri: uri, name: name}
      end
    end
  end
end
