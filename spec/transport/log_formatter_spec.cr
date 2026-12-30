# ported from spec/ruby_llm/transport/log_formatter_spec.rb @ ruby_llm 2.3.0.

require "../spec_helper"
require "../support/transport_helpers"

private alias LogFormatter = CrystalLLM::Transport::LogFormatter

private def config_with_key(key : String) : CrystalLLM::Configuration
  config = CrystalLLM::Configuration.new
  config.spec_transport_api_key = key
  config
end

# A formatter writing to *io*, logging bodies.
private def formatter_to(io : IO, filters = [] of LogFormatter::Filter) : LogFormatter
  backend = Log::IOBackend.new(io, dispatcher: Log::DispatchMode::Sync)
  LogFormatter.new(Log.new("spec", backend, Log::Severity::Debug), bodies: true, errors: true, filters: filters)
end

describe CrystalLLM::Transport::LogFormatter do
  it "filters the credentials of the request it logs from the response body" do
    io = IO::Memory.new
    LogFormatter.with_config(config_with_key("sk-first")) do
      formatter_to(io).response(TransportSpec.env(status: 401, body: %({"error":"bad key sk-first"})))
    end

    io.to_s.should contain("response: Status 401")
    io.to_s.should contain("bad key [FILTERED]")
    io.to_s.should_not contain("sk-first")
  end

  it "logs the request line and its body" do
    io = IO::Memory.new
    env = CrystalLLM::Transport::Env.new("post", URI.parse("http://127.0.0.1/v1/chat"),
      request_body: JSON.parse(%({"model":"m"})))
    formatter_to(io).request(env)

    io.to_s.should contain("request: POST http://127.0.0.1/v1/chat")
    io.to_s.should contain(%(request: {"model":"m"}))
  end

  it "filters the credentials of the request it logs from an exception" do
    io = IO::Memory.new
    LogFormatter.with_config(config_with_key("sk-first")) do
      formatter_to(io).exception(IO::Error.new("rejected sk-first"))
    end

    io.to_s.should contain("error: rejected [FILTERED]")
    io.to_s.should_not contain("sk-first")
  end

  it "logs the body of a failed response with its error" do
    io = IO::Memory.new
    error = CrystalLLM::BadRequestError.new("refused", response: http_response(400, "the provider said no"))
    formatter_to(io).exception(error)

    io.to_s.should contain("error: refused")
    io.to_s.should contain("error: the provider said no")
  end

  it "filters lines written without its own filters" do
    io = IO::Memory.new
    LogFormatter.with_config(config_with_key("sk-first")) do
      formatter_to(io).debug { "error: rejected sk-first" }
    end

    io.to_s.should contain("rejected [FILTERED]")
  end

  it "keeps the progname it is given" do
    io = IO::Memory.new
    LogFormatter.with_config(config_with_key("sk-first")) do
      formatter_to(io).debug("response") { "sk-first" }
    end

    io.to_s.should contain("response: [FILTERED]")
  end

  it "keeps the outer configuration after a request made inside another" do
    io = IO::Memory.new
    LogFormatter.with_config(config_with_key("sk-outer")) do
      LogFormatter.with_config(config_with_key("sk-inner")) { nil }
      formatter_to(io).response(TransportSpec.env(status: 401, body: "sk-outer"))
    end

    io.to_s.should contain("[FILTERED]")
    io.to_s.should_not contain("sk-outer")
  end

  it "prefers the configuration it was given over the one of the current request" do
    io = IO::Memory.new
    formatter = formatter_to(io)
    formatter.config = config_with_key("sk-own")
    LogFormatter.with_config(config_with_key("sk-other")) { formatter.debug { "sk-own sk-other" } }

    io.to_s.should contain("[FILTERED] sk-other")
  end

  it "filters a key that contains another key whole" do
    LogFormatter.redact("sent sk-abcdef", ["sk-abc", "sk-abcdef"]).should eq("sent [FILTERED]")
  end

  it "shortens what its filters match" do
    io = IO::Memory.new
    filters = [{/[A-Za-z0-9+\/=]{100,}/, "[BASE64 DATA]"}] of LogFormatter::Filter
    formatter_to(io, filters).response(TransportSpec.env(status: 200, body: %({"b64":"#{"QUJD" * 40}"})))

    io.to_s.should contain(%({"b64":"[BASE64 DATA]"}))
  end

  it "writes debug lines to the configuration logger with its credentials filtered" do
    io = IO::Memory.new
    config = config_with_key("sk-first")
    config.logger = Log.new("spec", Log::IOBackend.new(io, dispatcher: Log::DispatchMode::Sync), Log::Severity::Debug)

    LogFormatter.log_debug(config) { "chunk with sk-first" }

    io.to_s.should contain("chunk with [FILTERED]")
  end

  it "does not build a debug line the logger would drop" do
    config = config_with_key("sk-first")
    config.logger = Log.new("spec", nil, Log::Severity::Info)
    built = false

    LogFormatter.log_debug(config) { built = true; "line" }

    built.should be_false
  end
end
