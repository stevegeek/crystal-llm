# ported from lib/ruby_llm/transport/error_middleware.rb @ ruby_llm 2.3.0
require "json"
require "openssl"

module CrystalLLM
  module Transport
    # Turns a failed attempt into the matching `CrystalLLM::Error`: a failed
    # connection into a ConnectionError, and a failed response into the error
    # class its status and message call for.
    #
    # Sits directly above the adapter, inside the retry middleware, so it
    # runs once per attempt: streaming state stored by a previous attempt
    # must not leak into the next one.
    #
    # Divergences from ruby_llm:
    # - Faraday wraps network failures in `Faraday::ConnectionFailed`,
    #   `Faraday::TimeoutError`, and `Faraday::SSLError`. Crystal raises them
    #   as `IO::Error` (which covers `Socket::Error`, `IO::TimeoutError`, and
    #   `IO::EOFError`) and `OpenSSL::Error`; those are what becomes a
    #   ConnectionError, with the original exception as its `cause`.
    # - The request body is encoded again for every attempt (see
    #   `EncodeRequest`), so there is nothing to rewind here.
    # - `PROVIDER_KEY`, `STREAM_RESET_KEY`, and `STREAM_FAILURE_KEY` are the
    #   `provider`, `stream_reset`, and `stream_failure` properties of
    #   `Request::Options`.
    #
    # :nodoc:
    class ErrorMiddleware < Middleware
      CONTEXT_LENGTH_PATTERNS = [
        /context length/i,
        /context window/i,
        /exceeds?.*context size/i,
        /maximum context/i,
        /request (?:was )?too large/i,
        /too many tokens/i,
        /token count exceeds/i,
        /input[_\s-]?token/i,
        /input or output tokens? must be reduced/i,
        /reduce the length of messages/i,
        /prompt is too long/i,
        /context limit/i,
        /exceeded model token limit/i,
        /prompt exceeds max length/i,
        /input is too long/i,
        /longer than the maximum model length/i,
      ]

      RATE_LIMIT_PATTERNS = [
        /rate limit/i,
        /per minute/i,
        /per hour/i,
        /per day/i,
        /quota exceeded/i,
        /wait before trying again/i,
      ]

      OVERLOAD_PATTERNS = [
        /currently overloaded/i,
      ]

      PAYMENT_REQUIRED_PATTERNS = [
        /credit balance is too low/i,
        /\AResourceExhausted - token limit exceeded\s*\z/,
      ]

      PAYMENT_REQUIRED_CODES = %w[insufficient_quota]

      AUTHENTICATION_PATTERNS = [
        /api key not valid/i,
        /incorrect api key/i,
        /security token included in the request is (?:invalid|expired)/i,
      ]

      def initialize(@app : Middleware, *, @provider : Provider? = nil)
      end

      def call(env : Env) : Response
        provider = env.request.provider || @provider
        begin
          attempt(env, provider)
        rescue error : IO::Error | OpenSSL::Error
          raise error if env.request.stream_progress.try(&.callback_error).same?(error)

          raise ConnectionError.new(error.message, provider: provider.try(&.slug), cause: error)
        end
      end

      private def attempt(env : Env, provider : Provider?) : Response
        env.streaming_error_response = nil
        env.request.stream_reset.try(&.call)
        response = @app.call(env)
        env.request.stream_failure.try(&.call(env))
        apply_retry_delay(env, provider)
        ErrorMiddleware.parse_error(provider: provider, response: streaming_error_response(env))
        response
      rescue error : Error
        apply_raised_retry_delay(env, provider, error)
        raise error
      end

      # A rate limit reported inside a stream raises with no failed HTTP
      # status, so its hint is only on the error's own response.
      private def apply_raised_retry_delay(env : Env, provider : Provider?, error : Error) : Nil
        return apply_retry_delay(env, provider) unless rate_limit_report?(error)

        env.streaming_error_response ||= error.response
        env.response_headers ||= HTTP::Headers.new
        apply_retry_delay(env, provider, status: 429)
      end

      private def rate_limit_report?(error : Error) : Bool
        return true if error.is_a?(RateLimitError)

        body = error.response.try(&.body)
        return false unless body

        parts = body.as_a? || [body]
        parts.any? do |part|
          part.as_h?.try(&.["error"]?).try(&.as_h?).try(&.["code"]?).try(&.raw) == 429
        end
      end

      # The retry middleware only reads the standard Retry-After header, so
      # other retry hints are normalized into seconds here. A failed stream
      # usually raises while it is read and keeps its body in the stored
      # streaming error rather than on the response.
      private def apply_retry_delay(env : Env, provider : Provider?, status : Int32? = env.status) : Nil
        return unless status && status >= 400

        headers = env.response_headers
        return unless headers && !headers["Retry-After"]?

        delay = millisecond_retry_delay(headers) || provider_retry_delay(provider, env, status)
        headers["Retry-After"] = delay.to_s if delay
      end

      private def provider_retry_delay(provider : Provider?, env : Env, status : Int32) : Float64?
        return unless provider && status == 429

        provider.retry_delay(streaming_error_response(env)).try(&.to_f64)
      end

      private def millisecond_retry_delay(headers : HTTP::Headers) : Float64?
        value = headers["retry-after-ms"]?.try(&.strip.to_f64?)
        value / 1000 if value && value.finite? && value >= 0
      end

      private def streaming_error_response(env : Env) : Response
        env.streaming_error_response || env.response
      end

      # Raises the error *response* calls for, or returns nil for a response
      # that did not fail. *provider* reads the message, the error code, and
      # the status a 2xx response really means out of the body.
      #
      # *provider* is a Provider, or the Protocol reading a stream, which
      # answers the same questions, usually by asking its provider.
      def self.parse_error(*, provider : Provider | Protocol | Nil, response : Response) : Nil
        status = failure_status(provider, response)
        return if (200..399).includes?(status)

        message = provider ? message_text(provider.parse_error(response)) : nil
        raise build_error(message, status, response, provider)
      end

      private def self.failure_status(provider : Provider | Protocol | Nil, response : Response) : Int32
        return response.status unless (200..299).includes?(response.status)

        provider.try(&.error_status(response)) || response.status
      end

      # Providers hand back whatever their error body holds, which is not
      # always a String. Classification and the message use the rendered text.
      private def self.message_text(message : String) : String?
        message
      end

      private def self.message_text(message : JSON::Any) : String?
        raw = message.raw
        return if raw.nil?

        raw.is_a?(String) ? raw : message.to_json
      end

      private def self.message_text(message : Nil) : String?
        nil
      end

      private def self.build_error(message : String?, status : Int32, response : Response,
                                   provider : Provider | Protocol | Nil) : Error
        code = provider.try(&.parse_error_code(response))
        details = {
          response:         response,
          provider_message: message,
          provider:         provider.try(&.slug),
          error_code:       code,
          redact:           provider.try(&.config.redact_error_messages),
        }
        case provider.try(&.error_class_for(status)) || error_class(message, status, code.try(&.to_s))
        in .bad_request?             then BadRequestError.new(**details)
        in .unauthorized?            then UnauthorizedError.new(**details)
        in .payment_required?        then PaymentRequiredError.new(**details)
        in .forbidden?               then ForbiddenError.new(**details)
        in .context_length_exceeded? then ContextLengthExceededError.new(**details)
        in .rate_limit?              then RateLimitError.new(**details)
        in .server?                  then ServerError.new(**details)
        in .service_unavailable?     then ServiceUnavailableError.new(**details)
        in .overloaded?              then OverloadedError.new(**details)
        in .other?                   then Error.new(**details)
        end
      end

      # Crystal cannot hand back an error class to instantiate later without
      # requiring every Error subclass to share one constructor, so the class
      # is named here and built in `build_error`. A provider that uses a status
      # in its own way names one from `Provider#error_class_for`.
      enum ErrorClass
        BadRequest
        Unauthorized
        PaymentRequired
        Forbidden
        ContextLengthExceeded
        RateLimit
        Server
        ServiceUnavailable
        Overloaded
        Other
      end

      private def self.error_class(message : String?, status : Int32, code : String?) : ErrorClass
        case status
        when 400 then bad_request_class(message)
        when 401 then ErrorClass::Unauthorized
        when 402 then ErrorClass::PaymentRequired
        when 403 then authentication_failed?(message) ? ErrorClass::Unauthorized : ErrorClass::Forbidden
        when 413 then context_length_exceeded?(message) ? ErrorClass::ContextLengthExceeded : ErrorClass::Other
        when 429 then rate_limit_class(message, code)
        when 500 then ErrorClass::Server
        when 408, 502..504, 520..524
          ErrorClass::ServiceUnavailable
        when 529 then ErrorClass::Overloaded
        else          ErrorClass::Other
        end
      end

      private def self.bad_request_class(message : String?) : ErrorClass
        if authentication_failed?(message)
          ErrorClass::Unauthorized
        elsif context_length_exceeded?(message)
          ErrorClass::ContextLengthExceeded
        elsif rate_limited?(message)
          ErrorClass::RateLimit
        elsif overloaded?(message)
          ErrorClass::Overloaded
        elsif payment_required?(message)
          ErrorClass::PaymentRequired
        else
          ErrorClass::BadRequest
        end
      end

      private def self.rate_limit_class(message : String?, code : String?) : ErrorClass
        return ErrorClass::PaymentRequired if code && PAYMENT_REQUIRED_CODES.includes?(code)
        return ErrorClass::RateLimit if rate_limited?(message)
        return ErrorClass::PaymentRequired if payment_required?(message)
        return ErrorClass::ContextLengthExceeded if context_length_exceeded?(message)

        ErrorClass::RateLimit
      end

      private def self.context_length_exceeded?(message : String?) : Bool
        matches?(message, CONTEXT_LENGTH_PATTERNS)
      end

      private def self.overloaded?(message : String?) : Bool
        matches?(message, OVERLOAD_PATTERNS)
      end

      private def self.payment_required?(message : String?) : Bool
        matches?(message, PAYMENT_REQUIRED_PATTERNS)
      end

      private def self.rate_limited?(message : String?) : Bool
        matches?(message, RATE_LIMIT_PATTERNS)
      end

      private def self.authentication_failed?(message : String?) : Bool
        matches?(message, AUTHENTICATION_PATTERNS)
      end

      private def self.matches?(message : String?, patterns : Array(Regex)) : Bool
        return false if message.nil? || message.empty?

        patterns.any? { |pattern| message.matches?(pattern) }
      end
    end
  end
end
