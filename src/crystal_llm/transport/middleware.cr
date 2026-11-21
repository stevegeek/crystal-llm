# Crystal-only transport file (no ruby_llm counterpart).
#
# ruby_llm's transport is a Faraday middleware stack. Its own middleware
# (`ErrorMiddleware`, `UsageMiddleware`, `SigningMiddleware`, `JsonResponse`,
# `ReleaseRequest`) is ported in the files named after it. This file holds
# the base class and the Crystal counterparts of the middleware Faraday and
# its plugins supply: request encoding (`request :json`, `request
# :multipart`), retries (faraday-retry), response logging (`response
# :logger`), and `response :raise_error`.
require "http"
require "json"

module CrystalLLM
  module Transport
    # One layer of a connection's stack. `call` receives the environment of a
    # request, hands it to the next layer, and returns the response.
    abstract class Middleware
      abstract def call(env : Env) : Response
    end

    # Raised by `RaiseError` for a response with a 4xx or 5xx status: the
    # counterpart of the `Faraday::ClientError` and `Faraday::ServerError`
    # that `Connection.basic` connections raise in ruby_llm. It is not a
    # `CrystalLLM::Error`.
    class HTTPError < Exception
      getter response : Response

      def initialize(@response : Response)
        super("the server responded with status #{@response.status}")
      end

      def response_body : JSON::Any
        response.body
      end
    end

    # Raises `HTTPError` for a failed response.
    class RaiseError < Middleware
      def initialize(@app : Middleware)
      end

      def call(env : Env) : Response
        response = @app.call(env)
        raise HTTPError.new(response) if response.status >= 400

        response
      end
    end

    # Encodes the request body: a form that holds a file part as
    # `multipart/form-data`, anything else as JSON.
    #
    # It follows Faraday's rules. A body is sent as multipart when it holds a
    # part and no Content-Type was set, or when the Content-Type was set to
    # `multipart/form-data`. Otherwise a body is sent as JSON when no
    # Content-Type was set or a JSON one was; a String is taken as already
    # encoded.
    class EncodeRequest < Middleware
      JSON_TYPE      = "application/json"
      JSON_TYPE_LIKE = %r{^application/(vnd\..+\+)?json$}
      MULTIPART_TYPE = "multipart/form-data"

      def initialize(@app : Middleware)
      end

      def call(env : Env) : Response
        encode(env)
        @app.call(env)
      end

      private def encode(env : Env) : Nil
        type = env.request_headers["Content-Type"]?.to_s.split(';', 2).first.strip.downcase
        body = env.request_body

        if form = multipart_form(body, type)
          boundary = (env.request.boundary ||= Multipart.unique_boundary)
          env.request_headers["Content-Type"] = "#{MULTIPART_TYPE}; boundary=#{boundary}"
          env.request_body = Multipart.encode(form, boundary)
          return
        end

        case body
        when Multipart::Form
          env.request_headers["Content-Type"] ||= JSON_TYPE
          env.request_body = Multipart.to_json_any(body).to_json
        when JSON::Any
          env.request_headers["Content-Type"] ||= JSON_TYPE if json?(type)
          env.request_body = body.to_json
        when String
          env.request_headers["Content-Type"] ||= JSON_TYPE if !body.empty? && json?(type)
        end
      end

      private def json?(type : String) : Bool
        type.empty? || type.matches?(JSON_TYPE_LIKE)
      end

      private def multipart_form(body : Body, type : String) : Multipart::Form?
        case body
        when Multipart::Form
          return if body.empty?

          body if type == MULTIPART_TYPE || (type.empty? && Multipart.multipart?(body))
        when JSON::Any
          return unless type == MULTIPART_TYPE

          fields = body.as_h?
          return if fields.nil? || fields.empty?

          fields.transform_values { |value| Multipart.from_json(value).as(Multipart::Value) }
        end
      end
    end

    # Retries a failed request, as the faraday-retry middleware does with the
    # options `Connection` gives it: up to `max_retries` times, waiting
    # `retry_interval` seconds multiplied by `retry_backoff_factor` after
    # each attempt plus a random share of `retry_interval_randomness`. A
    # `Retry-After` or `RateLimit-Reset` response header longer than that
    # wait is honoured instead, and one longer than `retry_max_interval`
    # ends the retries at once.
    #
    # Requests with an idempotent method are retried on their own; any other
    # is retried only when `retry_if` says so.
    class Retry < Middleware
      IDEMPOTENT_METHODS = %w[delete get head options put]

      RETRY_AFTER      = "Retry-After"
      RATE_LIMIT_RESET = "RateLimit-Reset"

      # Waits between attempts. Specs replace it to record the waits.
      #
      # :nodoc:
      class_property sleeper : Proc(Float64, Nil) = ->(seconds : Float64) { sleep(seconds.seconds) }

      def initialize(@app : Middleware, *, @max : Int32, @interval : Float64, @max_interval : Float64,
                     @interval_randomness : Float64, @backoff_factor : Float64,
                     @retry_if : Proc(Env, Exception, Bool))
      end

      def call(env : Env) : Response
        retries = @max
        request_body = env.request_body
        loop do
          # A failed attempt leaves the encoded body behind.
          env.request_body = request_body
          begin
            return @app.call(env)
          rescue error
            # The failures worth another attempt: a lost connection, a rate
            # limit, and a server that failed or is overloaded.
            raise error unless retriable?(error)
            raise error unless retries.positive? && retry_request?(env, error)

            retries -= 1
            amount = calculate_sleep_amount(retries + 1, env)
            raise error unless amount

            Retry.sleeper.call(amount)
          end
        end
      end

      private def retriable?(error : Exception) : Bool
        case error
        when ConnectionError, RateLimitError, ServerError, ServiceUnavailableError, OverloadedError,
             IO::Error, OpenSSL::Error
          true
        else
          false
        end
      end

      private def retry_request?(env : Env, error : Exception) : Bool
        IDEMPOTENT_METHODS.includes?(env.method) || @retry_if.call(env, error)
      end

      # The seconds to wait before the next attempt, or nil when the
      # response asks for a longer wait than `retry_max_interval` allows.
      private def calculate_sleep_amount(retries : Int32, env : Env) : Float64?
        retry_after = calculate_retry_after(env)
        retry_interval = calculate_retry_interval(retries)
        return if retry_after && retry_after > @max_interval

        retry_after && retry_after >= retry_interval ? retry_after : retry_interval
      end

      private def calculate_retry_after(env : Env) : Float64?
        headers = env.response_headers
        return unless headers

        {RETRY_AFTER, RATE_LIMIT_RESET}.compact_map { |name| Retry.header_seconds(headers[name]?) }.max?
      end

      private def calculate_retry_interval(retries : Int32) : Float64
        retry_index = @max - retries
        current_interval = {@interval * (@backoff_factor ** retry_index), @max_interval}.min
        current_interval + Random.rand * @interval_randomness * @interval
      end

      # A retry header read as faraday-retry reads it: an HTTP date is the
      # time left until it, anything else the number it starts with, or 0.
      def self.header_seconds(value : String?) : Float64?
        return unless value

        if time = (HTTP.parse_time(value) rescue nil)
          return (time - Time.utc).total_seconds
        end

        value.lstrip[/\A[-+]?\d+(\.\d+)?([eE][-+]?\d+)?/]?.try(&.to_f64?) || 0.0
      end
    end

    # Logs each request and its response or failure at debug level through a
    # `LogFormatter`, as Faraday's `response :logger` does.
    class Logger < Middleware
      def initialize(@app : Middleware, @formatter : LogFormatter)
      end

      def call(env : Env) : Response
        @formatter.request(env)
        begin
          response = @app.call(env)
        rescue error
          @formatter.exception(error)
          raise error
        end
        @formatter.response(env)
        response
      end
    end
  end
end
