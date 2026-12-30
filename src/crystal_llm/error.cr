# ported from lib/ruby_llm/error.rb @ ruby_llm 2.3.0
require "json"

module CrystalLLM
  # Error is the base class for provider-operation errors raised by CrystalLLM,
  # including API, network, capability, and provider response-shape failures.
  # When an HTTP response is available, it wraps that response and normalizes
  # the message across providers. Subclasses map common HTTP status codes:
  # BadRequestError (400), UnauthorizedError (401), PaymentRequiredError (402),
  # ForbiddenError (403), RateLimitError (429), ServerError (500),
  # ServiceUnavailableError (502 to 504), and OverloadedError (529).
  #
  #     begin
  #       CrystalLLM.chat.ask "Translate 'hello' to French."
  #     rescue CrystalLLM::RateLimitError
  #       puts "Rate limit hit. Please wait a moment."
  #     rescue e : CrystalLLM::Error
  #       puts "API error: #{e.message}"
  #       puts e.response.try(&.status)
  #     end
  #
  # Local setup and programming errors, such as ConfigurationError and
  # ModelNotFoundError, inherit from Exception directly and are not caught by
  # rescuing Error.
  #
  # Divergences from ruby_llm:
  # - `response` is a `Transport::Response`, whatever built it: its `status`,
  #   `headers`, and `body` carry the provider's reply. The body is a
  #   `JSON::Any`: the parsed value of a JSON reply, a String otherwise.
  # - `error_code` keeps ruby_llm's rule (an Integer, or a String shaped like a
  #   code) and is typed `String | Int64 | Nil`.
  class Error < Exception
    # The HTTP response that caused the error, or nil when none is available.
    getter response : Transport::Response?

    # The slug of the provider that reported the error, or nil.
    getter provider : String?

    # The provider's own error code, or nil when it gave none.
    getter error_code : String | Int64 | Nil

    # What the provider wrote about the error, or nil.
    getter provider_message : String?

    # The protocol that sent the request the error answers, and the payload
    # it sent. Set when a request fails.
    #
    # :nodoc:
    property request_protocol : Protocol? = nil

    # :ditto:
    property request_payload : Hash(String, JSON::Any)? = nil

    @request_shape : RequestShape? = nil
    @request_shape_read = false

    # Returns a RequestShape describing the request that failed: its turns
    # and the size of each part, never their content. nil when the error
    # answers no request, or its protocol does not describe requests.
    def request_shape : RequestShape?
      return @request_shape if @request_shape_read

      @request_shape_read = true
      protocol = request_protocol
      payload = request_payload
      @request_shape = protocol && payload ? protocol.request_shape(payload) : nil
    end

    # :nodoc:
    def self.default_message : String?
      nil
    end

    # :nodoc:
    ERROR_CODE = /\A[A-Za-z][\w.:-]{0,63}\z/

    # Creates an error with *message*. Pass *response* to attach the HTTP
    # response, *provider* and *provider_message* for what the provider said,
    # and *error_code* for its code. *redact* overrides
    # `Configuration#redact_error_messages` for this error.
    #
    # Crystal does not chain exceptions on its own, so *cause* names the
    # exception this error wraps (Ruby sets it implicitly when raising inside
    # a rescue).
    def initialize(message : String? = nil, *, response : Transport::Response? = nil, provider : String? = nil,
                   provider_message : String? = nil, error_code : String | Int | Nil = nil,
                   redact : Bool? = nil, cause : Exception? = nil)
      @response = response
      @provider = provider
      @provider_message = provider_message
      @error_code = case error_code
                    when Int    then error_code.to_i64
                    when String then error_code.matches?(ERROR_CODE) ? error_code : nil
                    end
      redact = CrystalLLM.config.redact_error_messages if redact.nil?
      super(full_message_for(message, redact) || self.class.default_message, cause)
    end

    # The body of the HTTP response, or nil when there is no response or it
    # has no body.
    # A copy of the error with another *message*, as `Exception#exception`
    # returns in Ruby.
    #
    # :nodoc:
    def with_message(message : String) : self
      copy = dup
      copy.message = message
      copy
    end

    # :nodoc:
    protected def message=(@message : String)
    end

    def response_body : JSON::Any?
      body = response.try(&.body)
      body unless body.nil? || body.raw.nil?
    end

    private def full_message_for(message : String?, redact : Bool) : String?
      return message || (remote? ? redacted_message : nil) if redact
      return "#{message}: #{provider_message}" if message && provider_message

      message || provider_message || response_body_message
    end

    private def remote? : Bool
      !response.nil? || !provider_message.nil?
    end

    private def redacted_message : String
      status = response.try(&.status)
      text = "#{provider || redacted_source} returned #{status ? "HTTP #{status}" : "an error"}"
      error_code ? "#{text} (#{error_code})" : text
    end

    private def redacted_source : String
      "The provider"
    end

    private def response_body_message : String?
      body = response_body
      return unless body

      case raw = body.raw
      when String      then raw.empty? ? nil : raw
      when Array, Hash then raw.empty? ? nil : body.to_json
      else                  raw.to_s
      end
    end
  end

  # Raised when a deprecated API is used and
  # `Configuration#deprecation_behavior` is `"raise"`. With the default
  # `"warn"`, deprecations are logged instead.
  class DeprecationError < Exception; end

  # Raised when required configuration, such as a provider API key, is missing.
  class ConfigurationError < Exception; end

  # Raised when a prompt template cannot be found.
  class PromptNotFoundError < Exception; end

  # Raised when a named skill cannot be found.
  class SkillNotFoundError < Exception; end

  # Raised when a skill definition is invalid.
  class InvalidSkillError < Exception; end

  # Raised when a file a chat was asked for is not in its file store.
  class FileNotFoundError < Exception; end

  # Raised when a chat's file store has no room left.
  class FileStoreFullError < Exception; end

  # Raised when a message role outside system, user, assistant, or tool is used.
  class InvalidRoleError < Exception; end

  # Raised when the `choice:` option of `Chat#with_tool_options` is neither a
  # known mode nor the name of a registered tool.
  class InvalidToolChoiceError < Exception; end

  # Raised when a user message is staged while the last response still has
  # unanswered tool calls.
  class PendingToolCallsError < Exception; end

  # Raised when a chat exceeds its limit of tool rounds.
  class ToolRoundLimitError < Exception; end

  # Raised by `Chat#complete` when a structured answer still fails the
  # validator given to `Chat#with_schema(validate:)` once its retries are
  # spent. Every answer and the errors sent back stay in the conversation. Not
  # an `Error`, which a record takes for a failed request and a job may retry.
  #
  #     begin
  #       chat.ask "Generate an adult named Alice"
  #     rescue error : CrystalLLM::OutputValidationError
  #       error.errors              # => ["Age must be at least 18"]
  #       error.reply.try(&.parsed) # => {"name" => "Alice", "age" => 12}
  #     end
  class OutputValidationError < Exception
    # The errors the last answer failed with.
    getter errors : Array(String)

    # The last answer, the Message that failed validation.
    getter reply : Message?

    # Creates the error with *message*, the *errors* the last answer failed
    # with, and that answer as *reply*.
    def initialize(message : String? = nil, *, @errors : Array(String) = [] of String, @reply : Message? = nil)
      super(message)
    end
  end

  # Raised by `Chat#complete` when the turn has spent the limit set with
  # `Chat#with_tool_options(cost:)`, or when its cost is unknown because a
  # model has no price. Every tool call of the rounds that ran has its result,
  # so another `complete` continues with a fresh count. Not an `Error`, which a
  # record takes for a failed request and a job may retry.
  class CostLimitError < Exception; end

  # Raised inside a chat's tool call that ran past the seconds set with
  # `Tool.timeout` or `Chat#with_tool_options(timeout:)`, for a
  # `Tool.rescue_from` handler to answer. Without a handler, the model receives
  # the error's message as the call's result and the chat goes on.
  class ToolTimeoutError < Exception; end

  # Raised when a tool call is acted on while it is still running.
  class ToolCallRunningError < Exception; end

  # Raised when a requested model id is not in the model registry.
  class ModelNotFoundError < Exception; end

  # Raised when a model registry cannot be fetched, parsed, or persisted.
  class ModelRegistryError < Exception; end

  # Raised when an in-flight chat operation is cancelled with `Chat#cancel`.
  class CancelledError < Exception
    def initialize(message : String = "Chat generation cancelled")
      super(message)
    end
  end

  # Crystal-only: raised by the typed structured-output hatch (`Chat#ask_as`)
  # when the assistant response content is not the expected JSON String, so
  # `T.from_json` cannot run. ruby_llm has no typed counterpart.
  class SchemaResponseError < Exception; end

  # Raised when `Chat#with_provider_tools` is used with a provider that has no
  # server-tool support, or with an alias the provider's protocol does not
  # define.
  class UnsupportedServerToolError < Error; end

  # Raised when an attachment cannot be formatted for the selected provider,
  # for example an audio file sent to a model without audio input.
  class UnsupportedAttachmentError < Error
    # :nodoc:
    GUIDANCE = "Consider using a model that supports this attachment type."

    # :nodoc:
    def initialize(type : String? = nil)
      message = "Unsupported attachment type"
      message = "#{message}: #{type}" if type
      super("#{message}. #{GUIDANCE}")
    end
  end

  # Raised for HTTP 400 responses when the request is invalid.
  class BadRequestError < Error
    # :nodoc:
    def self.default_message : String?
      "Invalid request - please check your input"
    end
  end

  # Raised when the provider rejects a request parameter the model does not
  # support.
  class UnsupportedParameterError < BadRequestError
    # The name of the rejected parameter, or nil.
    getter parameter : String?

    # The request field the provider named, as a dotted path such as
    # "reasoning.effort", which a provider option may have set.
    #
    # :nodoc:
    property request_field : String? = nil

    def initialize(message : String? = nil, *, parameter : String? = nil, response : Transport::Response? = nil,
                   provider : String? = nil, provider_message : String? = nil,
                   error_code : String | Int | Nil = nil, redact : Bool? = nil, cause : Exception? = nil)
      @parameter = parameter
      super(message, response: response, provider: provider, provider_message: provider_message,
        error_code: error_code, redact: redact, cause: cause)
    end
  end

  # Raised for HTTP 403 responses when the API key lacks permission for the
  # requested resource.
  class ForbiddenError < Error
    # :nodoc:
    def self.default_message : String?
      "Forbidden - you do not have permission to access this resource"
    end
  end

  # Raised when the request exceeds the model's context window or token limits.
  class ContextLengthExceededError < Error
    # :nodoc:
    def self.default_message : String?
      "Context length exceeded"
    end
  end

  # Raised when a provider returns tool-call arguments that are not valid JSON,
  # often because the response was truncated mid-tool-call.
  class ToolCallParseError < Error
    # The normalized reason generation stopped, or nil.
    getter finish_reason : String?

    # :nodoc:
    def initialize(message : String? = nil, *, response : Transport::Response? = nil, finish_reason : String? = nil,
                   cause : Exception? = nil)
      @finish_reason = finish_reason
      super(message || default_message, response: response, cause: cause)
    end

    private def default_message : String
      message = "Provider returned malformed tool call arguments"
      (reason = finish_reason) ? "#{message} (finish_reason: #{reason})" : message
    end
  end

  # Raised when a response reached its output token limit while the model was
  # still writing a tool call.
  class ToolCallTruncatedError < ToolCallParseError
    # :nodoc:
    def initialize(message : String? = nil, *, response : Transport::Response? = nil, cause : Exception? = nil)
      super(message, response: response, finish_reason: "max_tokens", cause: cause)
    end

    private def default_message : String
      "The response reached its output token limit while writing a tool call (finish_reason: max_tokens)"
    end
  end

  # Raised when the provider's content filter blocks a request or a response.
  class ContentFilterError < Error; end

  # Raised for HTTP 529 responses when the provider is temporarily overloaded.
  class OverloadedError < Error
    # :nodoc:
    def self.default_message : String?
      "Service overloaded - please try again later"
    end
  end

  # Raised for HTTP 402 responses when the provider account has a billing or
  # quota problem.
  class PaymentRequiredError < Error
    # :nodoc:
    def self.default_message : String?
      "Payment required - please top up your account"
    end
  end

  # Raised for HTTP 429 responses when the provider rate limit is exceeded.
  class RateLimitError < Error
    # :nodoc:
    def self.default_message : String?
      "Rate limit exceeded - please wait a moment"
    end
  end

  # Raised for HTTP 500 responses when the provider reports a server error.
  class ServerError < Error
    # :nodoc:
    def self.default_message : String?
      "API server error - please try again"
    end
  end

  # Raised for HTTP 408, 502, 503, and 504 responses, and for the 520 to 524 a
  # proxy answers for a server that sent it an unexpected response, that it
  # cannot reach, or that did not answer in time, when the provider is
  # temporarily unavailable.
  class ServiceUnavailableError < Error
    # :nodoc:
    def self.default_message : String?
      "API server unavailable - please try again later"
    end
  end

  # Raised when a request never gets a whole answer from the provider or an MCP
  # server: the connection is refused or drops, TLS fails, the request times
  # out, or a stream closes before its answer ends. Provider requests are
  # retried first, following `Configuration#max_retries`, except a stream that
  # delivered events. The original exception, if any, is its `cause`.
  class ConnectionError < Error
    # Returns whether the connection failed because it timed out.
    #
    # ruby_llm checks for `Faraday::TimeoutError` (or a wrapped `Timeout::Error`
    # / `IO::TimeoutError`). The transport wraps the exception Crystal raised
    # as the `cause`: a read that waited too long is an `IO::TimeoutError`,
    # and a connection that timed out opening is a
    # `Transport::OpenTimeoutError`, which is one too.
    def timeout? : Bool
      cause.is_a?(IO::TimeoutError)
    end
  end

  # Raised for HTTP 401 responses when the API key is missing or invalid.
  class UnauthorizedError < Error
    # :nodoc:
    def self.default_message : String?
      "Invalid API key - check your credentials"
    end
  end
end
