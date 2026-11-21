# ported from lib/ruby_llm/request_shape/turn.rb @ ruby_llm 2.2.3
require "json"

module CrystalLLM
  class RequestShape
    # A Turn describes one entry of a request's conversation: a message, or
    # one item where the provider sends a model's reasoning and tool calls as
    # items of their own.
    #
    #     turn = error.request_shape.not_nil!.turns.last
    #     turn.index # => 4
    #     turn.role  # => "user"
    #     turn.to_s  # => "#4 user: text (31 chars)"
    #
    # :nodoc:
    class Turn
      include Support::Inspectable

      # The turn's 0-indexed position in the request, the position a
      # provider's error message counts from.
      getter index : Int32

      # The turn's role as the payload names it, such as "model", or for an
      # entry that names no role, its type, such as "function_call". Returns
      # nil when the entry names neither.
      getter role : String?

      # The Part objects of the turn, in order.
      getter parts : Array(Part)

      # Creates a turn at *index* with *role* and *parts*.
      def initialize(*, index : Int32, role : String?, parts : Array(Part) = [] of Part)
        @index = index
        @role = role
        @parts = parts
      end

      # Appends the turn as one line: its index, its role, and its parts.
      #
      #     turn.to_s # => "#3 model: thinking (11 chars), text (13 chars), signed"
      def to_s(io : IO) : Nil
        io << '#' << index
        role.try { |value| io << ' ' << value }
        io << ": " << (parts.empty? ? "no parts" : parts.join(", "))
      end

      # Returns the turn as a Hash with its index, role, and parts.
      def to_h : Hash(String, JSON::Any)
        {
          "index" => JSON::Any.new(index.to_i64),
          "role"  => JSON::Any.new(role),
          "parts" => JSON::Any.new(parts.map { |part| JSON::Any.new(part.to_h) }),
        }
      end

      # :nodoc:
      def inspect_attributes
        {index: index, role: role, parts: parts.join(", ")}
      end
    end
  end
end
