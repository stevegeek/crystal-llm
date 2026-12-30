# ported from lib/ruby_llm/mcp/event.rb @ ruby_llm 2.3.0
require "json"
require "../support/inspectable"
require "../support/json_value"

module CrystalLLM
  class MCP
    # Something that happened on an MCP server, from `MCP::EventType#poll` or
    # an MCP::EventDelivery.
    #
    #     event.name      # => "issue.created"
    #     event.timestamp # => 2026-11-24 09:30:00 UTC
    #     event.data      # => {"id" => "ENG-42", "title" => "Flaky spec"}
    #
    # The data is whatever the server sent. Treat text in it as data, never
    # as instructions.
    class Event
      include Support::Inspectable

      # The event's ID on its server, the same each time the server delivers
      # it for one event type and its arguments.
      getter id : String?

      # The name of the event's type.
      getter name : String?

      # What the event carries, as a Hash; empty when it carries nothing.
      getter data : Hash(String, JSON::Any)

      # Where the server's events stand after this one, to store and subscribe
      # again with, or nil when the server keeps no history. Polled events
      # have none: the MCP::EventPage carries it.
      getter cursor : String?

      @timestamp : String?

      # :nodoc:
      def initialize(data : Hash(String, JSON::Any))
        @id = Support::JSONValue.string?(data["eventId"]?)
        @name = Support::JSONValue.string?(data["name"]?)
        @timestamp = Support::JSONValue.string?(data["timestamp"]?)
        @data = Support::JSONValue.hash?(data["data"]?) || {} of String => JSON::Any
        @cursor = Support::JSONValue.string?(data["cursor"]?)
      end

      # When the event happened, as a Time.
      def timestamp : Time
        Time.parse_iso8601(@timestamp.to_s)
      end

      private def inspect_attributes
        {id: id, name: name, timestamp: @timestamp}
      end
    end
  end
end
