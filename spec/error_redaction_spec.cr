# ported from spec/ruby_llm/error_redaction_spec.rb @ ruby_llm 2.3.0
#
# Not ported:
# - "follows its own message with what the provider wrote": covered by
#   spec/error_spec.cr ("joins the message and what the provider wrote").
# - "falls back to the default message without a response": covered by
#   spec/error_spec.cr ("falls back to the default message for a local error").
#
# Refusals come from a local server every provider is pointed at. Protocols
# take their configuration from the provider they are built with, so "the
# protocol's configuration" is that provider's.
require "./spec_helper"
require "./support/transport_helpers"
require "./support/bedrock_provider"
require "./support/compatible_providers"
require "./support/judge_helpers"
require "./protocols/cohere_helper"
require "./protocols/interactions_helper"

module ErrorRedactionSpec
  PROMPT = "Summarize the Q3 salaries of Ada Lovelace"

  MODELS = {openai: "gpt-4.1-nano", anthropic: "claude-haiku-4-5", gemini: "gemini-2.5-flash"}

  def self.openai_refusal
    {error: {message: "Invalid content: '#{PROMPT}'", type: "invalid_request_error", code: nil}}
  end

  # Answers every request with *body* and *status*, with the OpenAI,
  # Anthropic, and Gemini providers of the global configuration pointed at
  # the server.
  def self.refuse(status : Int32, body, content_type : String = "application/json", &) : Nil
    text = body.is_a?(String) ? body : body.to_json
    handler = ->(context : HTTP::Server::Context, _count : Int32) do
      context.response.status_code = status
      context.response.content_type = content_type
      context.response.print(text)
    end
    TransportSpec.with_server(handler) do |base, _requests|
      configure(base)
      yield
    end
  end

  def self.configure(base : String) : Nil
    CrystalLLM::Provider.register(:openai, CrystalLLM::Providers::OpenAI)
    CrystalLLM::Provider.register(:anthropic, CrystalLLM::Providers::Anthropic)
    CrystalLLM::Provider.register(:gemini, CrystalLLM::Providers::Gemini)
    config = CrystalLLM.config
    config.openai_api_key = "test-key"
    config.openai_api_base = "#{base}/v1"
    config.anthropic_api_key = "test-key"
    config.anthropic_api_base = base
    config.gemini_api_key = "test-key"
    config.gemini_api_base = base
    config.max_retries = 0
    config.retry_interval = 0.0
    config.retry_interval_randomness = 0.0
  end

  def self.chat(provider : Symbol, context : CrystalLLM::Context? = nil) : CrystalLLM::Chat
    model = MODELS[provider]
    if context
      context.chat(model: model, provider: provider, assume_model_exists: true)
    else
      CrystalLLM.chat(model: model, provider: provider, assume_model_exists: true)
    end
  end

  def self.raised_by(& : ->) : CrystalLLM::Error
    yield
    raise "expected a CrystalLLM::Error"
  rescue error : CrystalLLM::Error
    error
  end

  # A configuration that quotes the provider, while the global one redacts.
  def self.quoting(config : CrystalLLM::Configuration) : CrystalLLM::Configuration
    config.redact_error_messages = false
    CrystalLLM.config.redact_error_messages = true
    config
  end
end

private alias Spec_ = ErrorRedactionSpec

describe "error redaction" do
  describe "without redaction" do
    it "quotes what the provider wrote, as before" do
      Spec_.refuse(400, Spec_.openai_refusal) do
        error = Spec_.raised_by { Spec_.chat(:openai).ask(Spec_::PROMPT) }

        error.should be_a(CrystalLLM::BadRequestError)
        error.message.should eq("Invalid content: '#{Spec_::PROMPT}'")
      end
    end
  end

  describe "with a context that disagrees with the global setting" do
    it "redacts for a context that turns redaction on" do
      Spec_.refuse(400, Spec_.openai_refusal) do
        context = CrystalLLM.context { |config| config.redact_error_messages = true }

        error = Spec_.raised_by { Spec_.chat(:openai, context).ask(Spec_::PROMPT) }

        error.message.should eq("openai returned HTTP 400 (invalid_request_error)")
      end
    end

    it "quotes the provider for a context that turns redaction off" do
      Spec_.refuse(400, Spec_.openai_refusal) do
        CrystalLLM.config.redact_error_messages = true
        context = CrystalLLM.context { |config| config.redact_error_messages = false }

        error = Spec_.raised_by { Spec_.chat(:openai, context).ask(Spec_::PROMPT) }

        error.message.should eq("Invalid content: '#{Spec_::PROMPT}'")
      end
    end

    it "redacts a failure reported in a successful response" do
      Spec_.refuse(200, {error: {message: Spec_::PROMPT, code: "failed"}}) do
        context = CrystalLLM.context { |config| config.redact_error_messages = true }

        error = Spec_.raised_by do
          context.moderate("hello", model: "omni-moderation-latest", provider: :openai, assume_model_exists: true)
        end

        error.message.not_nil!.should_not contain(Spec_::PROMPT)
      end
    end

    it "follows the protocol's configuration in CrystalLLM::Protocols::Cohere::Chat" do
      config = Spec_.quoting(CohereSpec.config)
      protocol = CohereSpec.protocol(CohereSpec.model, CohereSpec.provider(config))

      error = Spec_.raised_by { protocol.raise_failed_generation("wrote") }

      error.message.not_nil!.should contain(error.provider_message.not_nil!)
    end

    it "follows the protocol's configuration in CrystalLLM::Protocols::Interactions::Chat" do
      config = Spec_.quoting(InteractionsSpec.config)
      protocol = InteractionsSpec.protocol(CrystalLLM::Providers::Gemini.new(config))
      body = JSON.parse(%({"status": "failed", "errors": [{"message": "wrote"}]}))

      error = Spec_.raised_by { protocol.parse_completion_body(body, raw: nil) }

      error.message.not_nil!.should contain(error.provider_message.not_nil!)
    end

    it "follows the protocol's configuration in CrystalLLM::Protocols::SystemOne::Responses" do
      config = Spec_.quoting(CompatSpec.config { |c| c.typesafe_api_key = "test" })
      protocol = CrystalLLM::Protocols::SystemOne.new(CrystalLLM::Providers::TypeSafe.new(config),
        CompatSpec.model("jev-latest", "typesafe"))
      questions = JudgeSpec.questions(%({"a": {"type": "probability"}}))

      error = Spec_.raised_by do
        protocol.parse_judgment_response(http_json({usage: {} of String => String}), questions: questions)
      end

      error.message.not_nil!.should contain(error.provider_message.not_nil!)
    end

    it "follows the protocol's configuration in a failed Responses completion" do
      config = CrystalLLM.config.dup
      config.openai_api_key = "test"
      Spec_.quoting(config)
      provider = CrystalLLM::Providers::OpenAI.new(config)
      protocol = CrystalLLM::Providers::OpenAI::Responses.new(provider, nil)

      error = Spec_.raised_by do
        protocol.parse_completion_body(JSON.parse(%({"error": {"message": "wrote"}})), raw: nil)
      end

      error.message.not_nil!.should contain("wrote")
    end

    it "follows the protocol's configuration in OpenAI Decisions" do
      config = CrystalLLM.config.dup
      config.openai_api_key = "test"
      Spec_.quoting(config)
      protocol = CrystalLLM::Protocols::OpenAI::Decisions.new(CrystalLLM::Providers::OpenAI.new(config), nil)

      error = Spec_.raised_by do
        protocol.parse_judgment_response(http_json({} of String => String),
          questions: {} of String => CrystalLLM::Judge::Question)
      end

      error.message.not_nil!.should contain(error.provider_message.not_nil!)
    end
  end

  describe "with redaction" do
    it "names the status, provider, and error code of an OpenAI refusal" do
      Spec_.refuse(400, Spec_.openai_refusal) do
        CrystalLLM.config.redact_error_messages = true

        error = Spec_.raised_by { Spec_.chat(:openai).ask(Spec_::PROMPT) }

        error.should be_a(CrystalLLM::BadRequestError)
        error.message.should eq("openai returned HTTP 400 (invalid_request_error)")
        error.provider.should eq("openai")
        error.provider_message.not_nil!.should contain(Spec_::PROMPT)
        error.response_body.to_s.should contain(Spec_::PROMPT)
      end
    end

    it "leaves the prompt out of a streamed refusal" do
      Spec_.refuse(400, Spec_.openai_refusal) do
        CrystalLLM.config.redact_error_messages = true

        error = Spec_.raised_by { Spec_.chat(:openai).ask(Spec_::PROMPT) { |_chunk| nil } }

        error.message.should eq("openai returned HTTP 400 (invalid_request_error)")
      end
    end

    it "names Anthropic's error type" do
      Spec_.refuse(400, {type: "error", error: {type: "invalid_request_error", message: Spec_::PROMPT}}) do
        CrystalLLM.config.redact_error_messages = true

        error = Spec_.raised_by { Spec_.chat(:anthropic).ask(Spec_::PROMPT) }

        error.message.should eq("anthropic returned HTTP 400 (invalid_request_error)")
      end
    end

    it "names Gemini's error status" do
      Spec_.refuse(400, {error: {code: 400, message: Spec_::PROMPT, status: "INVALID_ARGUMENT"}}) do
        CrystalLLM.config.redact_error_messages = true

        error = Spec_.raised_by { Spec_.chat(:gemini).ask(Spec_::PROMPT) }

        error.message.should eq("gemini returned HTTP 400 (INVALID_ARGUMENT)")
      end
    end

    it "still classifies the error by what the provider wrote" do
      body = {error: {message: "This model's maximum context length is 8192 tokens: #{Spec_::PROMPT}",
                      type: "invalid_request_error", code: "context_length_exceeded"}}
      Spec_.refuse(400, body) do
        CrystalLLM.config.redact_error_messages = true

        error = Spec_.raised_by { Spec_.chat(:openai).ask(Spec_::PROMPT) }

        error.should be_a(CrystalLLM::ContextLengthExceededError)
        error.message.should eq("openai returned HTTP 400 (context_length_exceeded)")
      end
    end

    it "keeps the request shape on the error" do
      Spec_.refuse(400, Spec_.openai_refusal) do
        CrystalLLM.config.redact_error_messages = true

        error = Spec_.raised_by { Spec_.chat(:openai).ask(Spec_::PROMPT) }

        error.request_shape.not_nil!.turns.first.to_s.should eq("#0 user: text (#{Spec_::PROMPT.size} chars)")
      end
    end

    it "leaves out an error code that reads like text" do
      Spec_.refuse(500, {error: {message: Spec_::PROMPT, code: Spec_::PROMPT}}) do
        CrystalLLM.config.redact_error_messages = true

        error = Spec_.raised_by { Spec_.chat(:openai).ask(Spec_::PROMPT) }

        error.message.should eq("openai returned HTTP 500")
      end
    end

    it "leaves out a body that is not JSON" do
      Spec_.refuse(502, "<html>#{Spec_::PROMPT}</html>", content_type: "text/html") do
        CrystalLLM.config.redact_error_messages = true

        error = Spec_.raised_by { Spec_.chat(:openai).ask(Spec_::PROMPT) }

        error.message.should eq("openai returned HTTP 502")
      end
    end

    it "reads Bedrock's error type from its header or body, and Mantle's error code" do
      CrystalLLM.config.redact_error_messages = true
      provider = CrystalLLM::Providers::Bedrock.new(BedrockSpec.config(api_key: "key", secret_key: "secret"))
      header = CrystalLLM::Transport::Response.new(status: 400, body: JSON.parse({message: Spec_::PROMPT}.to_json),
        headers: HTTP::Headers{"X-Amzn-ErrorType" => "ValidationException:http://internal.amazon.com/coral/"})
      body = CrystalLLM::Transport::Response.new(status: 400,
        body: JSON.parse(%({"__type": "com.amazon.coral#ThrottlingException"})))
      mantle = CrystalLLM::Transport::Response.new(status: 400,
        body: JSON.parse(%({"error": {"code": "invalid_request_error"}})))

      provider.parse_error_code(header).should eq("ValidationException")
      provider.parse_error_code(body).should eq("ThrottlingException")
      provider.parse_error_code(mantle).should eq("invalid_request_error")
    end

    it "never takes a bare error string for a code" do
      Spec_.refuse(400, {error: "secret123"}) do
        CrystalLLM.config.redact_error_messages = true

        error = Spec_.raised_by { Spec_.chat(:openai).ask(Spec_::PROMPT) }

        error.message.should eq("openai returned HTTP 400")
        error.error_code.should be_nil
      end
    end

    it "names the OAuth error code of an authorization server that refuses" do
      CrystalLLM.config.redact_error_messages = true
      error = CrystalLLM::MCP::Error.new("auth.example.com refused the request", provider_message: Spec_::PROMPT,
        error_code: "invalid_client")

      error.message.should eq("auth.example.com refused the request")
      error.error_code.should eq("invalid_client")
    end

    it "keeps a message RubyLLM wrote and drops what the provider wrote after it" do
      CrystalLLM.config.redact_error_messages = true
      error = CrystalLLM::Error.new("OpenAI Decisions returned an invalid judgment", provider_message: Spec_::PROMPT)

      error.message.should eq("OpenAI Decisions returned an invalid judgment")
      error.provider_message.should eq(Spec_::PROMPT)
    end

    it "leaves the prompt out of a failed Responses completion" do
      CrystalLLM.config.redact_error_messages = true
      config = CrystalLLM.config.dup
      config.openai_api_key = "test"
      protocol = CrystalLLM::Providers::OpenAI::Responses.new(CrystalLLM::Providers::OpenAI.new(config), nil)
      body = JSON.parse({error: {message: Spec_::PROMPT, code: "server_error"}}.to_json)

      error = Spec_.raised_by { protocol.parse_completion_body(body, raw: nil) }

      error.should be_a(CrystalLLM::ServerError)
      error.message.not_nil!.should_not contain(Spec_::PROMPT)
    end

    it "names the JSON-RPC code of an MCP error" do
      CrystalLLM.config.redact_error_messages = true
      error = CrystalLLM::MCP::Error.new(provider_message: "No issue matches #{Spec_::PROMPT}", code: -32_602)

      error.message.should eq("The MCP server returned an error (-32602)")
      error.provider_message.not_nil!.should contain(Spec_::PROMPT)
    end

    it "names an MCP server's host when it answers over HTTP" do
      CrystalLLM.config.redact_error_messages = true
      response = CrystalLLM::Transport::Response.new(status: 500, body: "")
      error = CrystalLLM::MCP::Error.new(provider_message: Spec_::PROMPT, provider: "mcp.example.com", code: -32_603,
        response: response)

      error.message.should eq("mcp.example.com returned HTTP 500 (-32603)")
    end
  end
end

private def http_json(body) : CrystalLLM::Transport::Response
  CrystalLLM::Transport::Response.new(status: 200, body: JSON.parse(body.to_json))
end
