# ported from lib/ruby_llm/support/inspectable.rb @ ruby_llm 2.2.3
require "json"

module CrystalLLM
  module Support
    # Concise console output. Including classes declare what matters in
    # `inspect_attributes`; `#inspect` shows those on one line with long
    # strings truncated, and pretty printing follows `#inspect`. Inspection is
    # a summary, not the data: everything remains reachable through the readers.
    #
    # `inspect_attributes` returns a NamedTuple or a Hash of name => value.
    #
    # Divergence: ruby_llm names the nearest named ancestor so anonymous
    # subclasses print their parent's name; Crystal has no anonymous classes,
    # so the class's own name is used.
    module Inspectable
      # :nodoc:
      TRUNCATE_AT = 64

      # Appends a one-line summary of the object built from its
      # `inspect_attributes`, omitting empty ones and truncating long values.
      def inspect(io : IO) : Nil
        io << "#<" << self.class.name
        first = true
        inspect_attributes.each do |name, value|
          next if value.nil?
          next if value.responds_to?(:empty?) && value.empty?

          io << (first ? " " : ", ")
          first = false
          io << name << ": "
          format_for_inspect(value, io)
        end
        io << ">"
      end

      # :nodoc:
      def pretty_print(pp : PrettyPrint) : Nil
        pp.text(inspect)
      end

      # Returns the stock dump with every instance variable, for when the
      # one-line summary is not enough.
      def full_inspect : String
        String.build do |io|
          io << "#<" << self.class.name << ":0x"
          object_id.to_s(io, 16)
          {% for ivar, index in @type.instance_vars %}
            io << {{ index == 0 ? " " : ", " }} << "@" << {{ ivar.name.stringify }} << "="
            @{{ ivar.name }}.inspect(io)
          {% end %}
          io << ">"
        end
      end

      private def format_for_inspect(value, io : IO) : Nil
        if value.is_a?(String) && value.size > TRUNCATE_AT
          "#{value[0, TRUNCATE_AT]}...".inspect(io)
        elsif value.is_a?(JSON::Any)
          # A wire value reads as the JSON it is.
          value.to_json(io)
        else
          value.inspect(io)
        end
      end
    end
  end
end
