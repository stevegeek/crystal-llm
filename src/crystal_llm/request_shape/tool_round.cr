# ported from lib/ruby_llm/request_shape/tool_round.rb @ ruby_llm 2.3.0
require "json"

module CrystalLLM
  class RequestShape
    # A ToolRound describes a model turn that called tools and the results
    # the request sends back before the next model turn: how many of each,
    # and whether they pair up the way the provider matches them.
    #
    #     round.turn    # => 1
    #     round.calls   # => 2
    #     round.results # => 1
    #     round.paired? # => false
    #     round.to_s    # => "tool round at #1: 2 calls, 1 result, not paired"
    #
    # :nodoc:
    class ToolRound
      include Support::Inspectable

      # The index of the turn that made the calls.
      getter turn : Int32

      # The number of tool calls in the round.
      getter calls : Int32

      # The number of tool results sent back for the round.
      getter results : Int32

      # Creates a round at *turn* with the number of *calls* and *results*,
      # and whether they are *paired*.
      def initialize(*, turn : Int32, calls : Int32, results : Int32, paired : Bool)
        @turn = turn
        @calls = calls
        @results = results
        @paired = paired
      end

      # Returns whether every call has its result, matched the way the
      # provider matches them: by call id, or by position and tool name.
      def paired? : Bool
        @paired
      end

      # Appends the round in words.
      def to_s(io : IO) : Nil
        io << "tool round at #" << turn << ": " << counted(calls, "call") << ", "
        io << counted(results, "result") << ", " << (paired? ? "paired" : "not paired")
      end

      # Returns the round as a Hash with its turn, counts, and pairing.
      def to_h : Hash(String, JSON::Any)
        {
          "turn"    => JSON::Any.new(turn.to_i64),
          "calls"   => JSON::Any.new(calls.to_i64),
          "results" => JSON::Any.new(results.to_i64),
          "paired"  => JSON::Any.new(paired?),
        }
      end

      # :nodoc:
      def inspect_attributes
        to_h
      end

      private def counted(count : Int32, noun : String) : String
        "#{count} #{noun}#{"s" unless count == 1}"
      end
    end
  end
end
