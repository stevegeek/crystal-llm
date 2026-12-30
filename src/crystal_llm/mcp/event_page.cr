# ported from lib/ruby_llm/mcp/event_page.rb @ ruby_llm 2.3.0
require "json"
require "./event"

module CrystalLLM
  class MCP
    # What `MCP::EventType#poll` returns: the events since the cursor you
    # passed, and the cursor to pass next time.
    #
    #     page = issues.poll(cursor: trigger.cursor)
    #     page.map(&.id)     # => ["evt_1", "evt_2"]
    #     page.cursor        # => "history_99842"
    #     page.poll_interval # => 30.0
    class EventPage
      include Enumerable(Event)
      include Support::Inspectable

      # The cursor to poll with next, or nil when the server keeps no history.
      getter cursor : String?

      @events : Array(Event)
      @more : Bool
      @truncated : Bool
      @next_poll : Float64?

      # :nodoc:
      def initialize(data : Hash(String, JSON::Any))
        @events = (data["events"]?.try(&.as_a?) || [] of JSON::Any).compact_map(&.as_h?).map { |event| Event.new(event) }
        @cursor = Support::JSONValue.string?(data["cursor"]?)
        @more = data["hasMore"]?.try(&.raw) == true
        @truncated = data["truncated"]?.try(&.raw) == true
        @next_poll = Support::JSONValue.float?(data["nextPollMs"]?)
      end

      # Yields each MCP::Event, oldest first.
      def each(& : Event ->) : Nil
        @events.each { |event| yield event }
      end

      # Returns whether nothing happened.
      def empty? : Bool
        @events.empty?
      end

      # Returns whether more events wait on the server. Poll again right away
      # with `#cursor`.
      def more? : Bool
        @more
      end

      # Returns whether the server no longer had every event since the cursor
      # you passed, so some are missing.
      def truncated? : Bool
        @truncated
      end

      # How many seconds the server asks you to wait before polling again, or
      # nil.
      def poll_interval : Float64?
        @next_poll.try { |milliseconds| milliseconds / 1000.0 }
      end

      private def inspect_attributes
        {events: @events.size, cursor: cursor, more: more? || nil, truncated: truncated? || nil}
      end
    end
  end
end
