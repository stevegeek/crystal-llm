# ported from spec/ruby_llm/transport/error_middleware_spec.rb @ ruby_llm 2.3.0.

require "../spec_helper"
require "../support/transport_helpers"

private alias ErrorMiddleware = CrystalLLM::Transport::ErrorMiddleware
private alias Env = CrystalLLM::Transport::Env
private alias Response = CrystalLLM::Transport::Response

# A provider that answers with what a spec gives it.
private class CannedProvider < CrystalLLM::Provider
  property message : String | JSON::Any | Nil = nil
  property delay : Float64? = nil
  property code : String? = nil
  property parse_error_calls = 0

  def api_base : String
    "http://127.0.0.1:9/v1"
  end

  def parse_error(response : CrystalLLM::Transport::Response) : String | JSON::Any | Nil
    @parse_error_calls += 1
    message
  end

  def parse_error_code(response : CrystalLLM::Transport::Response) : String?
    code
  end

  def retry_delay(response : CrystalLLM::Transport::Response) : Float64?
    delay
  end
end

private def provider_returning(message : String | JSON::Any | Nil, delay : Float64? = nil) : CannedProvider
  provider = CannedProvider.new(CrystalLLM.config)
  provider.message = message
  provider.delay = delay
  provider
end

private def response(status : Int32, body : String = "{}") : Response
  Response.new(status: status, body: body)
end

private def parse_error(message : String | JSON::Any | Nil, status : Int32, *, code : String? = nil,
                        body : String = "{}") : Nil
  provider = provider_returning(message)
  provider.code = code
  ErrorMiddleware.parse_error(provider: provider, response: response(status, body))
end

private def bedrock : CrystalLLM::Providers::Bedrock
  config = CrystalLLM::Configuration.new
  config.bedrock_region = "us-east-1"
  config.bedrock_api_key = "key"
  config.bedrock_secret_key = "secret"
  CrystalLLM::Providers::Bedrock.new(config)
end

private def bedrock_response(status : Int32, type : String, message : String) : Response
  Response.new(status: status, body: {message: message}.to_json,
    headers: HTTP::Headers{"X-Amzn-ErrorType" => "#{type}:http://internal.amazon.com/coral/"})
end

# An app that answers by completing the environment it is given.
private def completing(status : Int32, headers : Hash(String, String)? = {} of String => String,
                       body : JSON::Any | String | Nil = %({"error":{"message":"Rate limit exceeded"}})) : SpecApp
  SpecApp.new do |env, _|
    env.status = status
    if headers
      built = HTTP::Headers.new
      headers.each { |name, value| built[name] = value }
      env.response_headers = built
    end
    env.body = body.is_a?(JSON::Any) ? body : JSON::Any.new(body)
    env.response
  end
end

private def retry_info_body(delay : String, code : Int32 = 429) : JSON::Any
  JSON.parse(%({"error":{"code":#{code},"details":[{"retryDelay":"#{delay}"}]}}))
end

# An app that raises a ServerError carrying a hand-built response, as a
# stream that reports its failure in an event does.
private def raised_while_reading(status : Int32, body : JSON::Any) : SpecApp
  SpecApp.new do |_env, _|
    raise CrystalLLM::ServerError.new(response: Response.new(status: status, body: body),
      provider_message: "Resource exhausted")
  end
end

describe CrystalLLM::Transport::ErrorMiddleware do
  describe "#call" do
    it "uses a parsed streaming error response when the response body was consumed" do
      parsed = Response.new(status: 402, body: JSON.parse(%({"error":{"message":"Your credit balance is too low"}})))
      app = SpecApp.new do |env, _|
        env.status = 400
        env.body = JSON::Any.new("")
        env.streaming_error_response = parsed
        env.response
      end
      provider = SpecTransportProvider.new(TransportSpec.config)

      expect_raises(CrystalLLM::PaymentRequiredError, "Your credit balance is too low") do
        ErrorMiddleware.new(app, provider: provider).call(TransportSpec.env)
      end
    end

    it "prefers the provider that travels with the request" do
      travelling = provider_returning("from the request")
      env = TransportSpec.env
      env.request.provider = travelling

      expect_raises(CrystalLLM::BadRequestError, "from the request") do
        ErrorMiddleware.new(completing(400), provider: provider_returning("from the stack")).call(env)
      end
    end

    it "returns a successful response" do
      env = TransportSpec.env
      result = ErrorMiddleware.new(completing(200, body: %({"ok":true}))).call(env)

      result.status.should eq(200)
    end

    it "forgets the streaming error of a previous attempt and tells the stream to start over" do
      resets = 0
      env = TransportSpec.env
      env.streaming_error_response = response(500)
      env.request.stream_reset = -> { resets += 1; nil }

      ErrorMiddleware.new(completing(200)).call(env)

      resets.should eq(1)
      env.streaming_error_response.should be_nil
    end

    it "wraps a failed connection in a ConnectionError naming the provider" do
      refused = Socket::ConnectError.new("Connection refused")
      app = SpecApp.new { |_env, _| raise refused }
      provider = SpecTransportProvider.new(TransportSpec.config)
      CrystalLLM::Provider.register(:transport, SpecTransportProvider)

      error = expect_raises(CrystalLLM::ConnectionError, "Connection refused") do
        ErrorMiddleware.new(app, provider: provider).call(TransportSpec.env)
      end
      error.cause.should be(refused)
      error.provider.should eq("transport")
      error.timeout?.should be_false
    end

    it "wraps a timeout and a TLS failure" do
      timeout = SpecApp.new { |_env, _| raise IO::TimeoutError.new("Read timed out") }
      tls = SpecApp.new { |_env, _| raise OpenSSL::Error.new("certificate verify failed") }

      expect_raises(CrystalLLM::ConnectionError) { ErrorMiddleware.new(timeout).call(TransportSpec.env) }
        .timeout?.should be_true
      expect_raises(CrystalLLM::ConnectionError) { ErrorMiddleware.new(tls).call(TransportSpec.env) }
        .timeout?.should be_false
    end

    it "leaves a network error the caller's own block raised as it is" do
      raised = IO::Error.new("the caller's own failure")
      progress = CrystalLLM::Transport::StreamProgress.new
      progress.callback_error = raised
      env = TransportSpec.env
      env.request.stream_progress = progress
      app = SpecApp.new { |_env, _| raise raised }

      expect_raises(IO::Error, "the caller's own failure") { ErrorMiddleware.new(app).call(env) }
        .should be(raised)
    end
  end

  describe ".parse_error with a non-string error body" do
    # A provider can answer a bad request with the whole error object, not a
    # string, and every 400 must still classify.
    it "classifies a non-string error body" do
      error = JSON.parse(%({"code":"validation_error","message":"Invalid input","type":"invalid_request_error"}))

      raised = expect_raises(CrystalLLM::BadRequestError) { parse_error(error, 400) }
      raised.provider_message.should eq(error.to_json)
    end

    it "still spots a context length message inside a non-string error body" do
      error = JSON.parse(%({"message":"This request exceeds the maximum context length for the model"}))

      expect_raises(CrystalLLM::ContextLengthExceededError) { parse_error(error, 400) }
    end

    it "still spots a rate limit message inside a non-string error body" do
      expect_raises(CrystalLLM::RateLimitError) { parse_error(JSON.parse(%({"message":"rate limit reached"})), 429) }
    end
  end

  describe ".parse_error with a bad request" do
    it "spots a rate limit reported as a bad request" do
      message = "Your requests to gpt-6-luna for gpt-6-luna in germanywestcentral have exceeded token rate limit."

      expect_raises(CrystalLLM::RateLimitError, message) { parse_error(message, 400) }
    end
  end

  describe "retry delay normalization" do
    it "copies the provider retry delay into Retry-After for the retry middleware" do
      env = TransportSpec.env
      provider = provider_returning("Rate limit exceeded", 12.5)

      expect_raises(CrystalLLM::RateLimitError) { ErrorMiddleware.new(completing(429), provider: provider).call(env) }
      env.response_headers.not_nil!["Retry-After"].should eq("12.5")
    end

    it "gives the provider the stored streaming error, whose body the response lacks" do
      provider = SpecTransportProvider.new(TransportSpec.config)
      env = TransportSpec.env
      app = SpecApp.new do |attempt, _|
        attempt.status = 429
        attempt.response_headers = HTTP::Headers.new
        attempt.streaming_error_response = attempt.merge(body: retry_info_body("30s")).response
        attempt.response
      end
      # The stored error is set while the body is read, after the reset.
      expect_raises(CrystalLLM::RateLimitError) { ErrorMiddleware.new(app, provider: provider).call(env) }
      env.response_headers.not_nil!["Retry-After"].should eq("30.0")
    end

    it "reads a streaming error stored only once the response has ended" do
      provider = SpecTransportProvider.new(TransportSpec.config)
      env = TransportSpec.env
      env.request.stream_failure = ->(ended : Env) do
        ended.streaming_error_response = ended.merge(body: retry_info_body("30s")).response
        nil
      end

      expect_raises(CrystalLLM::RateLimitError) do
        ErrorMiddleware.new(completing(429, body: nil), provider: provider).call(env)
      end
      env.response_headers.not_nil!["Retry-After"].should eq("30.0")
    end

    it "applies the hint when the error is raised while the stream is read" do
      provider = SpecTransportProvider.new(TransportSpec.config)
      env = TransportSpec.env
      app = SpecApp.new do |attempt, _|
        attempt.status = 429
        attempt.response_headers = HTTP::Headers.new
        attempt.streaming_error_response = attempt.merge(body: retry_info_body("30s")).response
        raise CrystalLLM::RateLimitError.new("Slow down")
      end

      expect_raises(CrystalLLM::RateLimitError) { ErrorMiddleware.new(app, provider: provider).call(env) }
      env.response_headers.not_nil!["Retry-After"].should eq("30.0")
    end

    describe "when a rate limit arrives inside the stream, with no failed HTTP status" do
      it "reads the hint from the raised error when the response never arrived" do
        provider = SpecTransportProvider.new(TransportSpec.config)
        env = TransportSpec.env

        expect_raises(CrystalLLM::ServerError) do
          ErrorMiddleware.new(raised_while_reading(500, retry_info_body("1s")), provider: provider).call(env)
        end
        env.response_headers.not_nil!["Retry-After"].should eq("1.0")
      end

      it "reads the hint when the response had already answered 200" do
        provider = SpecTransportProvider.new(TransportSpec.config)
        env = TransportSpec.env(status: 200, headers: {} of String => String)

        expect_raises(CrystalLLM::ServerError) do
          ErrorMiddleware.new(raised_while_reading(500, retry_info_body("1s")), provider: provider).call(env)
        end
        env.response_headers.not_nil!["Retry-After"].should eq("1.0")
      end

      it "reads the hint from any error classified as a rate limit" do
        provider = SpecTransportProvider.new(TransportSpec.config)
        body = JSON.parse(%({"error":{"details":[{"retryDelay":"1s"}]}}))
        app = SpecApp.new do |_env, _|
          raise CrystalLLM::RateLimitError.new(response: Response.new(status: 429, body: body),
            provider_message: "Slow down")
        end
        env = TransportSpec.env(status: 200, headers: {} of String => String)

        expect_raises(CrystalLLM::RateLimitError) { ErrorMiddleware.new(app, provider: provider).call(env) }
        env.response_headers.not_nil!["Retry-After"].should eq("1.0")
      end

      it "keeps a Retry-After the response sent" do
        provider = SpecTransportProvider.new(TransportSpec.config)
        env = TransportSpec.env(status: 200, headers: {"Retry-After" => "5"})

        expect_raises(CrystalLLM::ServerError) do
          ErrorMiddleware.new(raised_while_reading(500, retry_info_body("1s")), provider: provider).call(env)
        end
        env.response_headers.not_nil!["Retry-After"].should eq("5")
      end

      it "leaves other stream errors to the usual backoff" do
        provider = SpecTransportProvider.new(TransportSpec.config)
        env = TransportSpec.env

        expect_raises(CrystalLLM::ServerError) do
          ErrorMiddleware.new(raised_while_reading(500, retry_info_body("1s", 500)), provider: provider).call(env)
        end
        env.response_headers.should be_nil
      end
    end

    it "applies retry-after-ms when the error is raised while the stream is read" do
      env = TransportSpec.env(status: 429, headers: {"retry-after-ms" => "1500"})
      app = SpecApp.new { |_env, _| raise CrystalLLM::RateLimitError.new("Slow down") }

      expect_raises(CrystalLLM::RateLimitError) { ErrorMiddleware.new(app).call(env) }
      env.response_headers.not_nil!["Retry-After"].should eq("1.5")
    end

    it "keeps a Retry-After already sent by the provider" do
      provider = provider_returning("Rate limit exceeded", 120.0)
      env = TransportSpec.env
      headers = {"Retry-After" => "Wed, 21 Oct 2099 07:28:00 GMT", "retry-after-ms" => "1500"}

      expect_raises(CrystalLLM::RateLimitError) do
        ErrorMiddleware.new(completing(429, headers), provider: provider).call(env)
      end
      env.response_headers.not_nil!["Retry-After"].should eq("Wed, 21 Oct 2099 07:28:00 GMT")
    end

    [429, 500, 503, 529].each do |status|
      it "normalizes millisecond retry delays for HTTP #{status} without a provider" do
        env = TransportSpec.env

        expect_raises(CrystalLLM::Error) do
          ErrorMiddleware.new(completing(status, {"retry-after-ms" => "1500.5"})).call(env)
        end
        env.response_headers.not_nil!["Retry-After"].should eq("1.5005")
      end
    end

    it "preserves a zero millisecond delay ahead of provider reset hints" do
      provider = provider_returning("Rate limit exceeded", 120.0)
      env = TransportSpec.env

      expect_raises(CrystalLLM::RateLimitError) do
        ErrorMiddleware.new(completing(429, {"retry-after-ms" => "0"}), provider: provider).call(env)
      end
      env.response_headers.not_nil!["Retry-After"].should eq("0.0")
    end

    %w[invalid -1000 NaN Infinity 1e999].each do |value|
      it "falls back to provider timing when retry-after-ms is #{value}" do
        provider = provider_returning("Rate limit exceeded", 12.5)
        env = TransportSpec.env

        expect_raises(CrystalLLM::RateLimitError) do
          ErrorMiddleware.new(completing(429, {"retry-after-ms" => value}), provider: provider).call(env)
        end
        env.response_headers.not_nil!["Retry-After"].should eq("12.5")
      end
    end

    it "leaves responses without provider timing information alone" do
      env = TransportSpec.env

      expect_raises(CrystalLLM::RateLimitError) do
        ErrorMiddleware.new(completing(429), provider: provider_returning("Rate limit exceeded")).call(env)
      end
      env.response_headers.not_nil!["Retry-After"]?.should be_nil
    end

    it "handles rate limited responses without a provider" do
      env = TransportSpec.env

      expect_raises(CrystalLLM::RateLimitError) { ErrorMiddleware.new(completing(429)).call(env) }
      env.response_headers.not_nil!["Retry-After"]?.should be_nil
    end
  end

  describe ".parse_error" do
    it "maps 502, 503, and 504 to ServiceUnavailableError" do
      [502, 503, 504].each do |status|
        expect_raises(CrystalLLM::ServiceUnavailableError) { parse_error("provider error", status) }
      end
    end

    it "maps context-length-like 429 errors to ContextLengthExceededError" do
      expect_raises(CrystalLLM::ContextLengthExceededError) { parse_error("Request too large for model", 429) }
    end

    it "maps a 429 with the insufficient_quota code to PaymentRequiredError" do
      message = "You exceeded your current quota, please check your plan and billing details."

      expect_raises(CrystalLLM::PaymentRequiredError, message) { parse_error(message, 429, code: "insufficient_quota") }
    end

    it "keeps a quota 429 with another code as RateLimitError" do
      message = "You exceeded your current quota, please check your plan and billing details."

      expect_raises(CrystalLLM::RateLimitError, message) { parse_error(message, 429, code: "RESOURCE_EXHAUSTED") }
    end

    it "maps a 429 for a spent spending cap to PaymentRequiredError, which is not retried" do
      message = "ResourceExhausted - token limit exceeded"

      expect_raises(CrystalLLM::PaymentRequiredError, message) { parse_error(message, 429, body: message) }
    end

    it "keeps other 429s about token limits retryable" do
      ["token limit exceeded, please slow down", "ResourceExhausted - token limit exceeded, slow down"].each do |message|
        expect_raises(CrystalLLM::RateLimitError) { parse_error(message, 429) }
      end
    end

    it "maps timeouts and gateway failures to ServiceUnavailableError" do
      [408, 520, 521, 522, 523, 524].each do |status|
        expect_raises(CrystalLLM::ServiceUnavailableError) do
          ErrorMiddleware.parse_error(provider: nil, response: response(status, ""))
        end
      end
    end

    it "keeps regular 429 errors as RateLimitError" do
      expect_raises(CrystalLLM::RateLimitError) { parse_error("Rate limit exceeded", 429) }
    end

    it "raises UnauthorizedError for a rejected key whatever status reports it" do
      {
        "API key not valid. Please pass a valid API key."                                  => 400,
        "Incorrect API key provided. You can obtain an API key from https://console.x.ai." => 400,
        "The security token included in the request is invalid."                           => 403,
      }.each do |message, status|
        expect_raises(CrystalLLM::UnauthorizedError, message) { parse_error(message, status) }
      end
    end

    it "keeps 429 errors about token quotas as RateLimitError" do
      messages = [
        "You exceeded your current quota, please check your plan and billing details. " \
        "\n* Quota exceeded for metric: generativelanguage.googleapis.com/" \
        "generate_content_free_tier_input_token_count, " \
        "limit: 250000, model: gemini-2.5-flash\nPlease retry in 39.844676573s.",
        "Quota exceeded for aiplatform.googleapis.com/online_prediction_input_tokens_per_minute_per_base_model " \
        "with base model: anthropic-claude-haiku-4-5. Please submit a quota increase request.",
        "Too many tokens, please wait before trying again.",
      ]

      messages.each do |message|
        expect_raises(CrystalLLM::RateLimitError) { parse_error(message, 429) }.message.should eq(message)
      end
    end

    it "maps a 413 that calls the request too large to ContextLengthExceededError" do
      message = "failed to process LLM request: request was too large"

      expect_raises(CrystalLLM::ContextLengthExceededError, message) { parse_error(message, 413) }
    end

    it "keeps any other 413 a plain error" do
      message = "File exceeds the maximum upload size."

      expect_raises(CrystalLLM::Error, message) { parse_error(message, 413) }.class.should eq(CrystalLLM::Error)
    end

    [
      "This model's maximum context length is 8192 tokens.",
      "request (10015 tokens) exceeds the available context size (8192 tokens), try increasing it",
      "Invalid request: Your request exceeded model token limit: 262144 (requested: 1250059)",
      "Prompt exceeds max length",
      "Input is too long for requested model.",
      "The decoder prompt (length 40000) is longer than the maximum model length of 32768.",
      "prompt is too long: 209025 tokens > 200000 maximum",
      "input length and max_tokens exceed context limit: 900000 + 128000 > 1000000",
    ].each do |message|
      it "maps the 400 error #{message.inspect} to ContextLengthExceededError" do
        expect_raises(CrystalLLM::ContextLengthExceededError, message) { parse_error(message, 400) }
      end
    end

    it "keeps an invalid context-size setting as BadRequestError" do
      message = "Invalid context size: must be a positive integer"

      expect_raises(CrystalLLM::BadRequestError, message) { parse_error(message, 400) }
    end

    it "maps a currently overloaded 400 to OverloadedError" do
      [
        "Our servers are currently overloaded. Please try again later.",
        "The engine is currently overloaded, please try again later.",
      ].each do |message|
        expect_raises(CrystalLLM::OverloadedError, message) { parse_error(message, 400) }
      end
    end

    it "maps a credit balance 400 to PaymentRequiredError" do
      message = "Your credit balance is too low to access the API. " \
                "Please go to Plans & Billing to upgrade or purchase credits."

      expect_raises(CrystalLLM::PaymentRequiredError, message) { parse_error(message, 400) }
    end

    it "keeps a 400 that only mentions overloaded as BadRequestError" do
      expect_raises(CrystalLLM::BadRequestError, "Unknown parameter: overloaded") do
        parse_error("Unknown parameter: overloaded", 400)
      end
    end

    it "keeps regular 400 errors as BadRequestError" do
      expect_raises(CrystalLLM::BadRequestError) { parse_error("Invalid model specified", 400) }
    end

    it "leaves a successful response body alone" do
      provider = provider_returning("unused")

      ErrorMiddleware.parse_error(provider: provider, response: response(200, %({"choices":[]}))).should be_nil
      provider.parse_error_calls.should eq(0)
    end

    it "raises for a successful response the provider says really failed" do
      provider = SpecTransportProvider.new(TransportSpec.config)
      provider.success_status = 400

      expect_raises(CrystalLLM::BadRequestError, "quota") do
        ErrorMiddleware.parse_error(provider: provider, response: response(200, %({"error":{"message":"quota"}})))
      end
    end

    it "raises the base error for a status it does not map" do
      expect_raises(CrystalLLM::Error, "teapot") { parse_error("teapot", 418) }.class.should eq(CrystalLLM::Error)
    end

    it "maps 401 to UnauthorizedError" do
      expect_raises(CrystalLLM::UnauthorizedError) { parse_error("bad key", 401) }
    end

    it "maps 402 to PaymentRequiredError" do
      expect_raises(CrystalLLM::PaymentRequiredError) { parse_error("out of credit", 402) }
    end

    it "maps 403 to ForbiddenError" do
      expect_raises(CrystalLLM::ForbiddenError) { parse_error("nope", 403) }
    end

    it "maps 500 to ServerError" do
      expect_raises(CrystalLLM::ServerError) { parse_error("boom", 500) }
    end

    it "maps 529 to OverloadedError" do
      expect_raises(CrystalLLM::OverloadedError) { parse_error("overloaded", 529) }
    end

    it "treats an empty message as neither rate limited nor over the context window" do
      expect_raises(CrystalLLM::RateLimitError) { parse_error(nil, 429) }
    end

    it "works without a provider to parse the body" do
      expect_raises(CrystalLLM::ServerError) do
        ErrorMiddleware.parse_error(provider: nil, response: response(500))
      end
    end

    it "carries the response, the provider, its message, and its error code" do
      CrystalLLM::Provider.register(:transport, SpecTransportProvider)
      provider = SpecTransportProvider.new(TransportSpec.config)
      failed = response(400, %({"error":{"message":"Invalid input","code":"invalid_request_error"}}))

      error = expect_raises(CrystalLLM::BadRequestError, "Invalid input") do
        ErrorMiddleware.parse_error(provider: provider, response: failed)
      end
      error.response.should be(failed)
      error.provider.should eq("transport")
      error.provider_message.should eq("Invalid input")
      error.error_code.should eq("invalid_request_error")
    end

    it "redacts the message when the provider's configuration asks for it" do
      CrystalLLM::Provider.register(:transport, SpecTransportProvider)
      config = TransportSpec.config
      config.redact_error_messages = true
      failed = response(400, %({"error":{"message":"you sent: secret"}}))

      error = expect_raises(CrystalLLM::BadRequestError, "transport returned HTTP 400") do
        ErrorMiddleware.parse_error(provider: SpecTransportProvider.new(config), response: failed)
      end
      error.provider_message.should eq("you sent: secret")
    end
  end

  describe ".parse_error with a provider-specific status" do
    before_each { CrystalLLM::Provider.register(:bedrock, CrystalLLM::Providers::Bedrock) }

    it "maps Bedrock's 408 ModelTimeoutException to ServiceUnavailableError" do
      failed = bedrock_response(408, "ModelTimeoutException", "Model has timed out in processing the request.")

      error = expect_raises(CrystalLLM::ServiceUnavailableError) do
        ErrorMiddleware.parse_error(provider: bedrock, response: failed)
      end
      error.error_code.should eq("ModelTimeoutException")
      error.response.not_nil!.status.should eq(408)
    end

    it "maps Bedrock's 424 ModelErrorException to ServerError" do
      failed = bedrock_response(424, "ModelErrorException", "The model returned an error.")

      error = expect_raises(CrystalLLM::ServerError) do
        ErrorMiddleware.parse_error(provider: bedrock, response: failed)
      end
      error.error_code.should eq("ModelErrorException")
      error.response.not_nil!.status.should eq(424)
    end

    it "maps them when a Bedrock protocol reports a failed stream" do
      protocol = bedrock.protocols["converse"].new(bedrock)
      failed = bedrock_response(408, "ModelTimeoutException", "Model has timed out in processing the request.")

      expect_raises(CrystalLLM::ServiceUnavailableError) do
        ErrorMiddleware.parse_error(provider: protocol, response: failed)
      end
    end

    it "keeps the generic Error for the same status from other providers" do
      error = expect_raises(CrystalLLM::Error, "failed") { parse_error("failed", 424) }
      error.class.should eq(CrystalLLM::Error)
    end
  end

  describe "the provider's reading of an error body" do
    it "reads the message out of the usual shapes" do
      provider = SpecTransportProvider.new(TransportSpec.config)
      {
        %({"error":{"message":"nested"}})                                 => "nested",
        %({"error":"plain"})                                              => "plain",
        %({"message":"top level"})                                        => "top level",
        %({"detail":"a detail"})                                          => "a detail",
        %({"detail":[{"loc":["body","model"],"msg":"field required"}]})   => "body.model: field required",
        %([{"error":{"message":"first"}},{"error":{"message":"second"}}]) => "first. second",
        "not json at all"                                                 => "not json at all",
      }.each do |body, message|
        provider.parse_error(response(400, body)).should eq(message)
      end
      provider.parse_error(response(400, "")).should be_nil
    end

    it "reads the error code from the body" do
      provider = SpecTransportProvider.new(TransportSpec.config)
      {
        %({"error":{"code":"invalid_api_key"}})    => "invalid_api_key",
        %({"error":{"status":"INVALID_ARGUMENT"}}) => "INVALID_ARGUMENT",
        %({"error":{"type":"overloaded_error"}})   => "overloaded_error",
        %({"type":"error","code":"rate_limited"})  => "rate_limited",
        %({"type":"error"})                        => nil,
        %({"error":{"code":429}})                  => nil,
        %([{"error":{"code":"in_array"}}])         => "in_array",
      }.each do |body, code|
        provider.parse_error_code(response(400, body)).should eq(code)
      end
    end
  end
end
