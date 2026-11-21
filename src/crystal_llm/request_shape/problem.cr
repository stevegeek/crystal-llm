# ported from lib/ruby_llm/request_shape/problem.rb @ ruby_llm 2.2.3
require "json"

module CrystalLLM
  class RequestShape
    # A Problem is something in a request that providers are known to reject,
    # found by the protocol that rendered it: a part with no data, a tool
    # round whose calls and results do not pair up, a step that lacks the
    # signature the provider requires, or roles out of order.
    #
    #     problem.kind # => "part_without_data"
    #     problem.turn # => 3
    #     problem.part # => 0
    #     problem.to_s # => "problem at #3, part 0: thinking part carries no data"
    #
    # :nodoc:
    class Problem
      include Support::Inspectable

      # What is wrong: "part_without_data", "empty_turn", "unpaired_round",
      # "unmatched_result", "unsigned_call", "unsigned_thinking", or
      # "role_order".
      getter kind : String

      # The index of the turn the problem is in, or nil.
      getter turn : Int32?

      # The position of the part in the turn's parts, or nil when the problem
      # concerns the whole turn.
      getter part : Int32?

      # The id of the call an unmatched tool result names, the only id a
      # shape shows, or nil.
      getter call_id : String?

      # The problem in words.
      getter message : String

      # Creates a problem of *kind* described by *message*.
      def initialize(*, kind : String | Symbol, message : String, turn : Int32? = nil, part : Int32? = nil,
                     call_id : String? = nil)
        @kind = kind.to_s
        @message = message
        @turn = turn
        @part = part
        @call_id = call_id
      end

      # Appends the problem as one line, with where it is.
      def to_s(io : IO) : Nil
        if turn = @turn
          io << "problem at #" << turn
          @part.try { |part| io << ", part " << part }
          io << ": " << message
        else
          io << "problem: " << message
        end
        @call_id.try { |call_id| io << " (call id " << call_id << ")" }
      end

      # Returns the problem as a Hash, omitting attributes it does not have.
      def to_h : Hash(String, JSON::Any)
        hash = {"kind" => JSON::Any.new(kind)}
        turn.try { |value| hash["turn"] = JSON::Any.new(value.to_i64) }
        part.try { |value| hash["part"] = JSON::Any.new(value.to_i64) }
        call_id.try { |value| hash["call_id"] = JSON::Any.new(value) }
        hash["message"] = JSON::Any.new(message)
        hash
      end

      # :nodoc:
      def inspect_attributes
        to_h
      end
    end
  end
end
