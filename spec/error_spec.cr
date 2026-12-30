# ported from spec/ruby_llm/error_spec.rb @ ruby_llm 2.3.0.

require "./spec_helper"

describe CrystalLLM::Error do
  describe "#initialize" do
    it "uses the message and leaves response nil" do
      error = CrystalLLM::Error.new("something went wrong")
      error.message.should eq("something went wrong")
      error.response.should be_nil
    end

    it "works with raise" do
      expect_raises(CrystalLLM::Error, "something went wrong") do
        raise CrystalLLM::Error.new("something went wrong")
      end
    end

    it "stores the response and uses the provided message" do
      response = http_response(500, %({"error":"server error"}))
      error = CrystalLLM::Error.new("server error", response: response)
      error.response.should be(response)
      error.message.should eq("server error")
      error.response_body.should eq(%({"error":"server error"}))
    end

    it "falls back to the response body for the message" do
      CrystalLLM::Error.new(response: http_response(500, "raw body")).message.should eq("raw body")
    end

    it "falls back to the default message when the body is empty" do
      error = CrystalLLM::ServerError.new(response: http_response(500, ""))
      error.message.should eq(CrystalLLM::ServerError.default_message)
    end

    it "works without arguments" do
      error = CrystalLLM::Error.new
      error.response.should be_nil
      error.message.should be_nil
    end

    it "joins the message and what the provider wrote" do
      error = CrystalLLM::BadRequestError.new("Invalid request", provider_message: "model not found")
      error.message.should eq("Invalid request: model not found")
      error.provider_message.should eq("model not found")
    end

    it "uses what the provider wrote when there is no message" do
      CrystalLLM::Error.new(provider_message: "quota exceeded").message.should eq("quota exceeded")
    end

    it "keeps only error codes that look like codes" do
      CrystalLLM::Error.new("x", error_code: "invalid_request_error").error_code.should eq("invalid_request_error")
      CrystalLLM::Error.new("x", error_code: 429).error_code.should eq(429)
      CrystalLLM::Error.new("x", error_code: "not a code!").error_code.should be_nil
    end
  end

  describe "redaction" do
    it "leaves out what the provider wrote when asked to" do
      error = CrystalLLM::BadRequestError.new(
        response: http_response(400, "you sent: secret"), provider: "openai",
        provider_message: "you sent: secret", error_code: "invalid_request_error", redact: true
      )
      error.message.should eq("openai returned HTTP 400 (invalid_request_error)")
      error.provider_message.should eq("you sent: secret")
      error.response_body.should eq("you sent: secret")
    end

    it "follows the configuration by default" do
      CrystalLLM.config.redact_error_messages = true
      error = CrystalLLM::ServerError.new(response: http_response(500, "boom"))
      error.message.should eq("The provider returned HTTP 500")
    end

    it "keeps a message the library wrote itself" do
      CrystalLLM::Error.new("local problem", redact: true).message.should eq("local problem")
    end

    it "falls back to the default message for a local error" do
      CrystalLLM::RateLimitError.new(redact: true).message.should eq(CrystalLLM::RateLimitError.default_message)
    end

    it "names an error without a status" do
      CrystalLLM::Error.new(provider_message: "secret", redact: true).message
        .should eq("The provider returned an error")
    end
  end

  describe "subclasses" do
    it "accepts a plain message" do
      error = CrystalLLM::BadRequestError.new("bad request")
      error.message.should eq("bad request")
      error.response.should be_nil
    end

    it "keeps local setup and programming errors outside CrystalLLM::Error" do
      [
        CrystalLLM::ConfigurationError.new, CrystalLLM::PromptNotFoundError.new,
        CrystalLLM::InvalidRoleError.new, CrystalLLM::InvalidToolChoiceError.new,
        CrystalLLM::ModelNotFoundError.new, CrystalLLM::ModelRegistryError.new,
        CrystalLLM::CancelledError.new, CrystalLLM::DeprecationError.new,
      ].each do |error|
        error.is_a?(CrystalLLM::Error).should be_false
      end
    end

    it "gives a cancellation its own message" do
      CrystalLLM::CancelledError.new.message.should eq("Chat generation cancelled")
    end

    it "remembers the parameter a provider rejected" do
      error = CrystalLLM::UnsupportedParameterError.new("no temperature", parameter: "temperature")
      error.parameter.should eq("temperature")
      error.should be_a(CrystalLLM::BadRequestError)
    end
  end

  describe CrystalLLM::ToolCallParseError do
    it "stores the finish reason when available" do
      error = CrystalLLM::ToolCallParseError.new(finish_reason: "length")
      error.finish_reason.should eq("length")
      error.message.to_s.should contain("finish_reason: length")
    end

    it "has a default message without one" do
      CrystalLLM::ToolCallParseError.new.message.should eq("Provider returned malformed tool call arguments")
    end
  end

  describe CrystalLLM::ToolCallTruncatedError do
    it "is a tool call parse error that names the output token limit" do
      error = CrystalLLM::ToolCallTruncatedError.new
      error.should be_a(CrystalLLM::ToolCallParseError)
      error.finish_reason.should eq("max_tokens")
      error.message.should eq(
        "The response reached its output token limit while writing a tool call (finish_reason: max_tokens)"
      )
    end

    it "names the finish reason once when copied from its message" do
      error = CrystalLLM::ToolCallTruncatedError.new
      CrystalLLM::ToolCallTruncatedError.new(error.message).message.should eq(error.message)
    end
  end

  describe CrystalLLM::UnsupportedAttachmentError do
    it "is an operation error" do
      error = CrystalLLM::UnsupportedAttachmentError.new("audio/wav")
      error.should be_a(CrystalLLM::Error)
      error.response.should be_nil
    end

    it "names the unsupported type and gives guidance" do
      CrystalLLM::UnsupportedAttachmentError.new("application/zip").message.should eq(
        "Unsupported attachment type: application/zip. Consider using a model that supports this attachment type."
      )
    end

    it "omits the type when none is provided" do
      CrystalLLM::UnsupportedAttachmentError.new.message.should eq(
        "Unsupported attachment type. Consider using a model that supports this attachment type."
      )
    end
  end

  describe CrystalLLM::ConnectionError do
    it "knows a timeout from its cause" do
      error = CrystalLLM::ConnectionError.new("connection failed", cause: IO::TimeoutError.new("read timed out"))
      error.timeout?.should be_true
      CrystalLLM::ConnectionError.new("refused").timeout?.should be_false
    end
  end

  describe "default messages" do
    # A macro loop: a variable that holds these classes could hold any
    # Error class, and `MCP::TaskError.new` needs a task.
    {% for error_class, message in {
                                     CrystalLLM::BadRequestError            => "Invalid request - please check your input",
                                     CrystalLLM::ForbiddenError             => "Forbidden - you do not have permission to access this resource",
                                     CrystalLLM::ContextLengthExceededError => "Context length exceeded",
                                     CrystalLLM::OverloadedError            => "Service overloaded - please try again later",
                                     CrystalLLM::PaymentRequiredError       => "Payment required - please top up your account",
                                     CrystalLLM::RateLimitError             => "Rate limit exceeded - please wait a moment",
                                     CrystalLLM::ServerError                => "API server error - please try again",
                                     CrystalLLM::ServiceUnavailableError    => "API server unavailable - please try again later",
                                     CrystalLLM::UnauthorizedError          => "Invalid API key - check your credentials",
                                   } %}
      it "explains {{ error_class }} when the provider says nothing" do
        {{ error_class }}.default_message.should eq({{ message }})
        {{ error_class }}.new.message.should eq({{ message }})
      end
    {% end %}
  end
end
