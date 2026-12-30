# ported from lib/ruby_llm/mcp/event_delivery.rb @ ruby_llm 2.3.0
require "base64"
require "crypto/subtle"
require "json"
require "openssl/hmac"
require "./error"
require "./event"

module CrystalLLM
  class MCP
    # What an MCP server posts to the address you gave
    # `MCP::EventType#subscribe`. Build one from the request's headers and its
    # raw body, with the secret you subscribed with, and it checks the
    # signature first:
    #
    #     delivery = CrystalLLM::MCP::EventDelivery.new(request.headers, body, secret: trigger.secret)
    #     case delivery.kind
    #     when "event"        then trigger.fire(delivery.event)
    #     when "verification" then return json({challenge: delivery.challenge})
    #     when "gap"          then trigger.update!(cursor: delivery.cursor)
    #     when "terminated"   then trigger.stopped(delivery.error)
    #     end
    #     head :ok
    #
    # Answer a delivery that raises MCP::Error with a 401.
    #
    # A server checks a new address with a "verification" delivery while
    # `MCP::EventType#subscribe` waits, before your app knows the
    # subscription's ID. Pass *secret* every secret that has no ID yet, as an
    # Array, and `#secret` returns the one that signed the delivery.
    #
    # Servers deliver again after a failure, so skip a delivery whose `#id`
    # you have seen.
    #
    # The headers may be `HTTP::Headers`, a Hash of Strings in any letter
    # case, or any object that answers `[]?` with a header name.
    class EventDelivery
      include Support::Inspectable

      private TOLERANCE     = 300
      private STRICT_BASE64 = /\A(?:[A-Za-z0-9+\/]{4})*(?:[A-Za-z0-9+\/]{2}==|[A-Za-z0-9+\/]{3}=)?\z/

      # The delivery's ID, the same each time the server retries it.
      getter id : String

      # The ID of the MCP::EventSubscription the delivery belongs to.
      getter subscription_id : String

      # The secret that signed the delivery.
      getter secret : String

      @data : Hash(String, JSON::Any)

      # Reads the delivery from the request's *headers* and raw *body*, and
      # checks its signature against *secret*, one secret or several.
      #
      # Raises MCP::Error when none matches, when the delivery is more than
      # five minutes old, or when the body is not JSON.
      def initialize(headers, body : String | Bytes, *, secret : String | Enumerable(String?) | Enumerable(String) | Nil)
        body = String.new(body) if body.is_a?(Bytes)
        secrets = secret.is_a?(Enumerable) ? secret.compact_map(&.as(String?)) : [secret].compact
        @id = header(headers, "webhook-id")
        @subscription_id = header(headers, "X-MCP-Subscription-Id")
        @secret = ""
        @data = {} of String => JSON::Any
        @secret = signer(headers, body, secrets)
        @data = parse_body(body)
      end

      # What the delivery is: "event" for something that happened,
      # "verification" when the server checks your address, "gap" when events
      # were lost, and "terminated" when the subscription ended.
      def kind : String
        Support::JSONValue.string?(@data["type"]?) || "event"
      end

      # The MCP::Event of an "event" delivery, or nil.
      def event : Event?
        Event.new(@data) if kind == "event"
      end

      # The value a "verification" delivery asks you to send back, as
      # `{challenge: ...}` in a successful JSON response, or nil.
      def challenge : String?
        Support::JSONValue.string?(@data["challenge"]?)
      end

      # Where the server's events stand, to store and subscribe again with:
      # after the event of an "event" delivery, and after the lost events of a
      # "gap" one. nil when the server keeps no history.
      def cursor : String?
        Support::JSONValue.string?(@data["cursor"]?)
      end

      # Why a "terminated" subscription ended, as an MCP::Error with the
      # server's code, or nil.
      def error : Error?
        reason = Support::JSONValue.hash?(@data["error"]?) || return
        Error.new(provider_message: Support::JSONValue.string?(reason["message"]?),
          code: Support::JSONValue.integer?(reason["code"]?), data: reason["data"]?)
      end

      private def parse_body(body : String) : Hash(String, JSON::Any)
        parsed = begin
          JSON.parse(body)
        rescue JSON::ParseException
          raise Error.new("The MCP event delivery is not JSON")
        end
        parsed.as_h? || raise Error.new("The MCP event delivery must be a JSON object")
      end

      private def header(headers : Hash, name : String) : String
        value = headers[name]?
        value ||= headers.find { |key, _| key.to_s.compare(name, case_insensitive: true) == 0 }.try(&.last)
        value.to_s
      end

      private def header(headers, name : String) : String
        headers[name]?.to_s
      end

      private def signer(headers, body : String, secrets : Array(String)) : String
        timestamp = header(headers, "webhook-timestamp")
        sent_at = timestamp.to_i64?(strict: false) || 0_i64
        raise Error.new("The MCP event delivery is too old") if (now.to_unix - sent_at).abs > TOLERANCE

        signatures = header(headers, "webhook-signature").split.compact_map do |entry|
          entry.lchop("v1,") if entry.starts_with?("v1,")
        end
        secrets.find { |secret| signed?(signatures, secret, "#{id}.#{timestamp}.#{body}") } ||
          raise Error.new("The signature of the MCP event delivery does not match")
      end

      private def now : Time
        Time.utc
      end

      private def signed?(signatures : Array(String), secret : String, content : String) : Bool
        key = decode_key(secret) || return false
        expected = Base64.strict_encode(OpenSSL::HMAC.digest(:sha256, key, content))
        signatures.any? do |signature|
          signature.bytesize == expected.bytesize && Crypto::Subtle.constant_time_compare(signature, expected)
        end
      end

      private def decode_key(secret : String) : Bytes?
        encoded = secret.lchop("whsec_")
        return if encoded.empty? || !encoded.matches?(STRICT_BASE64)

        Base64.decode(encoded)
      end

      private def inspect_attributes
        {kind: kind, id: id, subscription_id: subscription_id}
      end
    end
  end
end
