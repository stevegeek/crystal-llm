# ported from spec/ruby_llm/transport/connection_logging_spec.rb @ ruby_llm 2.3.0.

require "../spec_helper"
require "../support/transport_helpers"

private alias Connection = CrystalLLM::Transport::Connection

private def logger_to(io : IO, level : Log::Severity = Log::Severity::Debug) : Log
  Log.new("spec", Log::IOBackend.new(io, dispatcher: Log::DispatchMode::Sync), level)
end

private def settings(config : CrystalLLM::Configuration) : Connection::Settings
  Connection.new(SpecTransportProvider.new(config), config).settings_for(false)
end

private def echoing(body : String, status : Int32 = 200)
  ->(context : HTTP::Server::Context, _count : Int32) do
    context.response.status_code = status
    context.response.content_type = "text/plain"
    context.response.print(body)
  end
end

describe CrystalLLM::Transport::Connection do
  describe "logging" do
    it "logs through the logger of the config it was given" do
      config = TransportSpec.config
      logger = logger_to(IO::Memory.new)
      config.logger = logger

      settings(config).logger.should be(logger)
    end

    it "logs through the global logger otherwise" do
      config = CrystalLLM::Configuration.new
      config.logger = nil

      settings(config).logger.should be(CrystalLLM.logger)
    end

    it "disables body logging when the log level is above debug" do
      config = TransportSpec.config
      config.logger = logger_to(IO::Memory.new, Log::Severity::Info)

      settings(config).log_bodies.should be_false
    end

    it "enables body logging when the log level is debug" do
      config = TransportSpec.config
      config.logger = logger_to(IO::Memory.new, Log::Severity::Debug)

      settings(config).log_bodies.should be_true
    end

    it "keeps bodies out of a debug log when log_bodies is false" do
      config = TransportSpec.config
      config.logger = logger_to(IO::Memory.new, Log::Severity::Debug)
      config.log_bodies = false

      settings(config).log_bodies.should be_false
    end

    it "logs bodies above debug level when log_bodies is true" do
      config = TransportSpec.config
      config.logger = logger_to(IO::Memory.new, Log::Severity::Info)
      config.log_bodies = true

      settings(config).log_bodies.should be_true
    end

    it "logs the request, the response, and their bodies at debug level" do
      io = IO::Memory.new
      TransportSpec.with_server(echoing("an answer")) do |base, _requests|
        config = TransportSpec.config("#{base}/v1")
        config.logger = logger_to(io)

        Connection.new(SpecTransportProvider.new(config), config).post("echo", JSON.parse(%({"prompt":"a question"})))

        io.to_s.should contain("request: POST #{base}/v1/echo")
        io.to_s.should contain(%(request: {"prompt":"a question"}))
        io.to_s.should contain("response: Status 200")
        io.to_s.should contain("response: an answer")
      end
    end

    it "leaves the bodies out when log_bodies is false" do
      io = IO::Memory.new
      TransportSpec.with_server(echoing("an answer")) do |base, _requests|
        config = TransportSpec.config("#{base}/v1")
        config.logger = logger_to(io)
        config.log_bodies = false

        Connection.new(SpecTransportProvider.new(config), config).post("echo", JSON.parse(%({"prompt":"a question"})))

        io.to_s.should contain("response: Status 200")
        io.to_s.should_not contain("a question")
        io.to_s.should_not contain("an answer")
      end
    end

    it "filters its configured credentials from a logged response body" do
      io = IO::Memory.new
      TransportSpec.with_server(echoing("you sent sk-echoed")) do |base, _requests|
        config = TransportSpec.config("#{base}/v1")
        config.logger = logger_to(io)
        config.spec_transport_api_key = "sk-echoed"

        Connection.new(SpecTransportProvider.new(config), config).get("echo")

        io.to_s.should contain("you sent [FILTERED]")
        io.to_s.should_not contain("sk-echoed")
      end
    end

    it "shortens base64 data and embedding arrays in a logged body" do
      io = IO::Memory.new
      body = %({"b64":"#{"QUJD" * 40}","embedding":[#{(["-0.0123"] * 40).join(", ")}]})
      TransportSpec.with_server(echoing(body)) do |base, _requests|
        config = TransportSpec.config("#{base}/v1")
        config.logger = logger_to(io)

        Connection.new(SpecTransportProvider.new(config), config).get("echo")

        io.to_s.should contain("[BASE64 DATA]")
        io.to_s.should contain("[EMBEDDINGS ARRAY]")
      end
    end

    # Crystal cannot time a regular expression; its engine gives up at a match
    # limit, which this pattern sets as low as it goes.
    it "keeps the response when a log filter gives up" do
      io = IO::Memory.new
      filters = [{Regex.new("(*LIMIT_MATCH=1)(x+x+)+y|x"), "z"}]
      formatter = CrystalLLM::Transport::LogFormatter.new(logger_to(io), bodies: true, filters: filters)

      formatter.response(CrystalLLM::Transport::Env.new("get", URI.parse("http://127.0.0.1/"), status: 200, body: "xxxxxx"))

      io.to_s.should contain("[NOT LOGGED: FILTER TIMED OUT]")
      io.to_s.should_not contain("xxxxxx")
    end

    it "logs a failure and the body the provider sent with it" do
      io = IO::Memory.new
      TransportSpec.with_server(echoing(%({"error":{"message":"no such model"}}), 400)) do |base, _requests|
        config = TransportSpec.config("#{base}/v1")
        config.logger = logger_to(io)

        expect_raises(CrystalLLM::BadRequestError) do
          Connection.new(SpecTransportProvider.new(config), config).get("echo")
        end
        io.to_s.should contain("error: no such model")
      end
    end

    it "filters credentials from the failures a basic connection logs" do
      io = IO::Memory.new
      config = CrystalLLM::Configuration.new
      config.logger = logger_to(io)
      config.spec_transport_api_key = "sk-echoed"
      TransportSpec.with_server(echoing("refused for sk-echoed", 500)) do |base, _requests|
        client = Connection.basic(config) do |faraday|
          faraday.use CrystalLLM::Transport::ErrorMiddleware, provider: SpecTransportProvider.new(config)
        end

        expect_raises(CrystalLLM::ServerError) { client.get("#{base}/token") }
        io.to_s.should contain("refused for [FILTERED]")
        io.to_s.should_not contain("sk-echoed")
      end
    end
  end
end
