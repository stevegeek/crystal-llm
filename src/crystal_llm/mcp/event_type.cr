# ported from lib/ruby_llm/mcp/event_type.rb @ ruby_llm 2.3.0
require "json"
require "./error"
require "./event_page"
require "./event_subscription"
require "./param_headers"

module CrystalLLM
  class MCP
    # A kind of event an MCP server announces, as the Events extension
    # describes: an issue created, an email received. `MCP#event_types` lists
    # them, and `MCP#event_type` fills one in with the arguments that say
    # which events you want.
    #
    #     issues = linear.event_type("issue.created", team: "ENG")
    #     issues.delivery # => ["poll", "webhook"]
    #
    # Ask for what happened since a cursor with `#poll`, or have the server
    # post events to your app with `#subscribe`. The server keeps no
    # subscription for polling, so store the cursor with your own records.
    class EventType
      include Support::Inspectable

      # :nodoc:
      EXTENSION = "io.modelcontextprotocol/events"

      # The event type's name, such as `"issue.created"`.
      getter name : String?

      # What the event is, or nil.
      getter description : String?

      # How the server delivers the events: any of "poll", "push", and
      # "webhook".
      getter delivery : Array(String)

      # The JSON Schema of the arguments the event type takes.
      getter parameters_schema : Hash(String, JSON::Any)?

      # The JSON Schema of an event's data.
      getter payload_schema : Hash(String, JSON::Any)?

      # The arguments that say which events you want, as `MCP#event_type`
      # received them.
      getter arguments : Hash(String, JSON::Any)

      # The event types *client*'s server lists. Servers declare events as an
      # extension, or as a capability of their own in the form that predates
      # it.
      #
      # :nodoc:
      def self.offered(client : Client) : Array(EventType)
        capabilities = Support::JSONValue.hash?(client.server["capabilities"]?) || {} of String => JSON::Any
        offered = Support::JSONValue.truthy?(Support::JSONValue.dig?(capabilities, "extensions", EXTENSION)) ||
                  Support::JSONValue.truthy?(capabilities["events"]?)
        return [] of EventType unless offered

        client.list("events/list", "events").compact_map(&.as_h?)
          .select { |data| ParamHeaders.valid?(data, "event") }
          .map { |data| new(client, data) }
      end

      # :nodoc:
      def self.named(types : Array(EventType), name : String | Symbol, server : String) : EventType
        types.find { |type| type.name == name.to_s } || raise Error.new("#{server} does not announce #{name} events")
      end

      # :nodoc:
      def initialize(@client : Client, @data : Hash(String, JSON::Any),
                     @arguments : Hash(String, JSON::Any) = {} of String => JSON::Any)
        @name = Support::JSONValue.string?(@data["name"]?)
        @description = Support::JSONValue.string?(@data["description"]?)
        @delivery = Support::JSONValue.strings(@data["delivery"]?)
        @parameters_schema = Support::JSONValue.hash?(@data["inputSchema"]?)
        @payload_schema = Support::JSONValue.hash?(@data["payloadSchema"]?)
      end

      # :nodoc:
      def with(arguments : Hash(String, JSON::Any)) : EventType
        EventType.new(@client, @data, arguments)
      end

      # Asks the server what happened since *cursor* and returns an
      # MCP::EventPage. Without a cursor, the page is empty and carries the
      # cursor to poll from next. *max_age*, in seconds, skips events older
      # than that, and *limit* caps how many come back.
      #
      #     page = issues.poll(cursor: trigger.cursor)
      #     page.each { |event| trigger.fire(event) }
      #     trigger.update!(cursor: page.cursor)
      def poll(*, cursor : String? = nil, max_age : Number? = nil, limit : Int? = nil) : EventPage
        params = {"cursor" => JSON::Any.new(cursor)}
        max_age.try { |seconds| params["maxAgeMs"] = milliseconds(seconds) }
        limit.try { |count| params["maxEvents"] = JSON::Any.new(count.to_i64) }
        EventPage.new(request("events/poll", params))
      end

      # Has the server post the events to *url*, an `https` address of your
      # app, signed with *secret*. Returns an MCP::EventSubscription.
      # Subscribe again with the same *url* before its `refresh_before` to
      # keep it, passing the last cursor you stored, and a new *secret* to
      # rotate it.
      #
      # The server may check the address before it answers, so store the
      # secret where the app that receives the events reads it before you
      # subscribe; see MCP::EventDelivery. *secret* is `whsec_` followed by 24
      # to 64 random bytes in base64:
      #
      #     secret = "whsec_#{Random::Secure.base64(32)}"
      #     subscription = issues.subscribe(url: linear_events_url, secret: secret)
      #
      # *ttl*, in seconds, suggests how long the subscription lasts, and
      # `Float64::INFINITY` asks for one that never expires.
      def subscribe(*, url : String, secret : String, cursor : String? = nil, max_age : Number? = nil,
                    ttl : Number? = nil) : EventSubscription
        delivery = {"mode" => JSON::Any.new("webhook"), "url" => JSON::Any.new(url), "secret" => JSON::Any.new(secret)}
        params = {"delivery" => JSON::Any.new(delivery), "cursor" => JSON::Any.new(cursor)}
        max_age.try { |seconds| params["maxAgeMs"] = milliseconds(seconds) }
        ttl.try do |seconds|
          params["ttlMs"] = seconds == Float64::INFINITY ? JSON::Any.new(nil) : milliseconds(seconds)
        end
        EventSubscription.new(request("events/subscribe", params))
      end

      # Ends the subscription that posts these events to *url*. Returns
      # `self`.
      def unsubscribe(*, url : String) : self
        delivery = {"mode" => JSON::Any.new("webhook"), "url" => JSON::Any.new(url)}
        request("events/unsubscribe", {"delivery" => JSON::Any.new(delivery)})
        self
      end

      private def request(method : String, params : Hash(String, JSON::Any)) : Hash(String, JSON::Any)
        named = {"name" => JSON::Any.new(name), "arguments" => JSON::Any.new(arguments)}
        @client.request(method, named.merge(params), headers: ParamHeaders.for(@data, arguments))
      end

      private def milliseconds(seconds : Number) : JSON::Any
        JSON::Any.new((seconds.to_f64 * 1000).round.to_i64)
      end

      private def inspect_attributes
        {name: name, delivery: delivery, arguments: arguments.empty? ? nil : JSON::Any.new(arguments)}
      end
    end
  end
end
