# ported from lib/ruby_llm/mcp/event_subscription.rb @ ruby_llm 2.3.0
require "json"
require "../support/inspectable"
require "../support/json_value"

module CrystalLLM
  class MCP
    # What `MCP::EventType#subscribe` returns: the server's subscription that
    # posts events to your app.
    #
    #     subscription = issues.subscribe(url: linear_events_url, secret: secret)
    #     subscription.id             # => "sub_a3f1c8e2b0d49f7e"
    #     subscription.refresh_before # => 2026-11-25 09:30:00 UTC
    #
    # The server holds the subscription, so store what you need of it with
    # your own records: the ID, the secret, and the cursor.
    class EventSubscription
      include Support::Inspectable

      # The subscription's ID on its server, which each MCP::EventDelivery
      # carries. It stays the same when you subscribe again.
      getter id : String?

      # Where the server's events stand, to store and subscribe again with, or
      # nil when the server keeps no history.
      getter cursor : String?

      # Why the server's last delivery failed, such as `"timeout"` or
      # `"http_5xx"`, when subscribing again says so, or nil.
      getter last_error : String?

      @refresh_before : String?
      @truncated : Bool

      # :nodoc:
      def initialize(data : Hash(String, JSON::Any))
        @id = Support::JSONValue.string?(data["id"]?)
        @refresh_before = Support::JSONValue.string?(data["refreshBefore"]?)
        @cursor = Support::JSONValue.string?(data["cursor"]?)
        @truncated = data["truncated"]?.try(&.raw) == true
        @last_error = Support::JSONValue.string?(Support::JSONValue.dig?(data, "deliveryStatus", "lastError"))
      end

      # When to subscribe again by, as a Time, or nil for a subscription that
      # never expires.
      def refresh_before : Time?
        @refresh_before.try { |time| Time.parse_iso8601(time) }
      end

      # Returns whether the server no longer had every event since the cursor
      # you passed, so some are missing.
      def truncated? : Bool
        @truncated
      end

      private def inspect_attributes
        {id: id, refresh_before: @refresh_before, last_error: last_error}
      end
    end
  end
end
