# ported from spec/ruby_llm/transport/connection_retry_spec.rb @ ruby_llm 2.3.0,
# against a server on 127.0.0.1 where the Ruby specs stub requests.
#
# Not ported: "keeps no credentials on the failure a cancelled ... stopped at":
# Crystal sets no `cause` on its own, so a CancelledError does not hold the
# failed response.

require "../spec_helper"
require "../support/transport_helpers"

private alias Connection = CrystalLLM::Transport::Connection

private def connection_to(base : String, *, max_retries : Int32 = 1, retry_max_interval : Int32 = 30) : Connection
  config = TransportSpec.config("#{base}/v1")
  config.max_retries = max_retries
  config.retry_max_interval = retry_max_interval
  Connection.new(TransportSpec.provider(config), config)
end

private RATE_LIMITED = %({"error":{"message":"Rate limit reached"}})

# Fails the first request with *status* and *headers*, then answers 200.
private def failing_once(status : Int32, headers : Hash(String, String) = {} of String => String,
                         body : String = RATE_LIMITED)
  ->(context : HTTP::Server::Context, count : Int32) do
    if count == 1
      TransportSpec.json(context, status, body, headers)
    else
      TransportSpec.json(context, 200, "{}")
    end
  end
end

private def always(status : Int32, headers : Hash(String, String) = {} of String => String,
                   body : String = RATE_LIMITED)
  ->(context : HTTP::Server::Context, _count : Int32) { TransportSpec.json(context, status, body, headers) }
end

private def env(method : String = "post") : CrystalLLM::Transport::Env
  TransportSpec.env(method: method)
end

# Accepts connections, never answers, and yields its port and how many it
# accepted.
private def with_silent_server(& : Int32, Array(TCPSocket) ->) : Nil
  server = TCPServer.new("127.0.0.1", 0)
  accepted = [] of TCPSocket
  spawn do
    while socket = server.accept?
      accepted << socket
    end
  end
  begin
    yield server.local_address.port, accepted
  ensure
    accepted.each(&.close)
    server.close
  end
end

# Breaks off the TLS handshake of the first *failures* connections, then
# answers 200, and yields its port and how many connections it accepted.
private def with_broken_tls_server(failures : Int32, & : Int32, Array(TCPSocket) ->) : Nil
  fixtures = File.join(__DIR__, "..", "fixtures", "transport")
  context = OpenSSL::SSL::Context::Server.new
  context.certificate_chain = File.join(fixtures, "localhost.crt")
  context.private_key = File.join(fixtures, "localhost.key")
  server = TCPServer.new("127.0.0.1", 0)
  accepted = [] of TCPSocket
  spawn do
    while socket = server.accept?
      accepted << socket
      if accepted.size <= failures
        socket << "this is not TLS\r\n"
        socket.close
        next
      end
      tls = OpenSSL::SSL::Socket::Server.new(socket, context)
      HTTP::Request.from_io(tls)
      tls << "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}"
      tls.close
    end
  end
  begin
    yield server.local_address.port, accepted
  ensure
    server.close
  end
end

private def tls_connection_to(port : Int32) : Connection
  config = TransportSpec.config("https://127.0.0.1:#{port}/v1")
  config.max_retries = 1
  config.ssl = {verify: false}
  Connection.new(TransportSpec.provider(config), config)
end

private def impatient_connection_to(base : String) : Connection
  config = TransportSpec.config("#{base}/v1")
  config.max_retries = 1
  config.request_timeout = 1
  config.connect_timeout = 0.2
  Connection.new(TransportSpec.provider(config), config)
end

describe CrystalLLM::Transport::Connection do
  describe "retry policy" do
    it "retries POST requests for transient failures" do
      Connection.retry_if(env, nil).should be_true
    end

    it "does not retry a POST once its stream has delivered chunks" do
      progress = CrystalLLM::Transport::StreamProgress.new
      progress.started = true
      request = env
      request.request.stream_progress = progress

      Connection.retry_if(request, nil).should be_false
    end

    it "does not retry a POST the caller marked non-idempotent" do
      request = env
      request.request.idempotent = false

      Connection.retry_if(request, nil).should be_false
    end

    it "leaves a PATCH alone" do
      Connection.retry_if(env("patch"), nil).should be_false
    end

    it "retries an error without a response while a fallback is ready" do
      retried = Connection.with_fallback_ready(->(_error : CrystalLLM::Error) { true }) do
        Connection.retry_if(env, CrystalLLM::RateLimitError.new("Slow down"))
      end

      retried.should be_true
    end

    it "stops retrying once the chat is cancelled" do
      checkpoint = -> { raise CrystalLLM::CancelledError.new; nil }

      expect_raises(CrystalLLM::CancelledError) do
        CrystalLLM::Support::Cancellation.watch(checkpoint) { Connection.retry_if(env, nil) }
      end
    end
  end

  describe "rate limit retry timing" do
    it "retries after the provider supplies a delay" do
      TransportSpec.with_server(failing_once(429, {"x-spec-reset" => "0"})) do |base, requests|
        connection_to(base).post("chat/completions", JSON.parse("{}")).status.should eq(200)
        requests.size.should eq(2)
      end
    end

    it "gives up immediately when the provider asks to wait longer than retry_max_interval" do
      TransportSpec.with_server(always(429, {"x-spec-reset" => "360"})) do |base, requests|
        expect_raises(CrystalLLM::RateLimitError) do
          connection_to(base, retry_max_interval: 5).post("chat/completions", JSON.parse("{}"))
        end
        requests.size.should eq(1)
      end
    end

    describe "while a fallback is ready" do
      it "waits out a retry hint of up to two seconds" do
        TransportSpec.with_server(failing_once(429, {"Retry-After" => "2"})) do |base, requests|
          response = Connection.with_fallback_ready(->(_error : CrystalLLM::Error) { true }) do
            connection_to(base).post("chat/completions", JSON.parse("{}"))
          end

          response.status.should eq(200)
          TransportSpec.delays.should eq([2.0])
          requests.size.should eq(2)
        end
      end

      it "leaves a longer retry hint to the fallback" do
        TransportSpec.with_server(failing_once(429, {"Retry-After" => "2.5"})) do |base, requests|
          expect_raises(CrystalLLM::RateLimitError) do
            Connection.with_fallback_ready(->(_error : CrystalLLM::Error) { true }) do
              connection_to(base).post("chat/completions", JSON.parse("{}"))
            end
          end
          requests.size.should eq(1)
        end
      end

      it "reads a retry hint given as an HTTP date" do
        date = HTTP.format_time(Time.utc + 20.seconds)
        TransportSpec.with_server(failing_once(429, {"Retry-After" => date})) do |base, requests|
          expect_raises(CrystalLLM::RateLimitError) do
            Connection.with_fallback_ready(->(_error : CrystalLLM::Error) { true }) do
              connection_to(base).post("chat/completions", JSON.parse("{}"))
            end
          end
          requests.size.should eq(1)
        end
      end

      it "retries on a retry hint it cannot read" do
        TransportSpec.with_server(failing_once(429, {"Retry-After" => "soon"})) do |base, requests|
          response = Connection.with_fallback_ready(->(_error : CrystalLLM::Error) { true }) do
            connection_to(base).post("chat/completions", JSON.parse("{}"))
          end

          response.status.should eq(200)
          requests.size.should eq(2)
        end
      end

      it "waits as before when the fallback would not take the error" do
        TransportSpec.with_server(failing_once(429, {"Retry-After" => "20"})) do |base, requests|
          ready = ->(error : CrystalLLM::Error) { !error.is_a?(CrystalLLM::RateLimitError) }
          response = Connection.with_fallback_ready(ready) do
            connection_to(base).post("chat/completions", JSON.parse("{}"))
          end

          response.status.should eq(200)
          TransportSpec.delays.should eq([20.0])
          requests.size.should eq(2)
        end
      end

      it "leaves a failed connection to the fallback" do
        base = "http://127.0.0.1:#{TransportSpec.closed_port}"
        accepted = [] of CrystalLLM::Error

        expect_raises(CrystalLLM::ConnectionError) do
          Connection.with_fallback_ready(->(error : CrystalLLM::Error) { accepted << error; true }) do
            connection_to(base, max_retries: 3).post("chat/completions", JSON.parse("{}"))
          end
        end
        accepted.size.should eq(1)
        TransportSpec.delays.should be_empty
      end

      it "leaves a timeout to the fallback" do
        with_silent_server do |port, accepted|
          expect_raises(CrystalLLM::ConnectionError) do
            Connection.with_fallback_ready(->(_error : CrystalLLM::Error) { true }) do
              impatient_connection_to("http://127.0.0.1:#{port}").post("chat/completions", JSON.parse("{}"))
            end
          end
          accepted.size.should eq(1)
        end
      end

      it "restores the previous fallback when the block returns" do
        Connection.with_fallback_ready(->(_error : CrystalLLM::Error) { true }) { nil }

        Connection::FALLBACK.get.should be_nil
      end
    end

    it "retries a request that fails with a server error" do
      TransportSpec.with_server(failing_once(500, body: %({"error":{"message":"Internal server error"}}))) do |base, requests|
        connection_to(base).post("chat/completions", JSON.parse("{}")).status.should eq(200)
        requests.size.should eq(2)
      end
    end

    it "retries transient failures until the server recovers, within max_retries" do
      handler = ->(context : HTTP::Server::Context, count : Int32) do
        count <= 2 ? TransportSpec.json(context, 503, %({"error":{"message":"unavailable"}})) : TransportSpec.json(context, 200, "{}")
      end
      TransportSpec.with_server(handler) do |base, requests|
        connection_to(base, max_retries: 3).post("chat/completions", JSON.parse("{}")).status.should eq(200)
        requests.size.should eq(3)
      end
    end

    it "raises the mapped error after max_retries + 1 attempts" do
      TransportSpec.with_server(always(503)) do |base, requests|
        expect_raises(CrystalLLM::ServiceUnavailableError) do
          connection_to(base, max_retries: 2).post("chat/completions", JSON.parse("{}"))
        end
        requests.size.should eq(3)
      end
    end

    it "does not retry a request the provider refused" do
      TransportSpec.with_server(always(400, body: %({"error":{"message":"bad request"}}))) do |base, requests|
        expect_raises(CrystalLLM::BadRequestError, "bad request") do
          connection_to(base, max_retries: 3).post("chat/completions", JSON.parse("{}"))
        end
        requests.size.should eq(1)
      end
    end

    it "backs off by retry_interval times retry_backoff_factor, capped at retry_max_interval" do
      TransportSpec.with_server(always(503)) do |base, _requests|
        config = TransportSpec.config("#{base}/v1")
        config.max_retries = 4
        config.retry_interval = 1.0
        config.retry_backoff_factor = 3
        config.retry_max_interval = 10
        connection = Connection.new(TransportSpec.provider(config), config)

        expect_raises(CrystalLLM::ServiceUnavailableError) { connection.post("chat/completions", JSON.parse("{}")) }
        TransportSpec.delays.should eq([1.0, 3.0, 9.0, 10.0])
      end
    end

    it "adds a random share of retry_interval_randomness to each wait" do
      TransportSpec.with_server(always(503)) do |base, _requests|
        config = TransportSpec.config("#{base}/v1")
        config.max_retries = 3
        config.retry_interval = 1.0
        config.retry_backoff_factor = 1
        config.retry_interval_randomness = 0.5
        connection = Connection.new(TransportSpec.provider(config), config)

        expect_raises(CrystalLLM::ServiceUnavailableError) { connection.post("chat/completions", JSON.parse("{}")) }
        TransportSpec.delays.size.should eq(3)
        TransportSpec.delays.each { |delay| (1.0..1.5).should contain(delay) }
      end
    end

    it "raises a ConnectionError after retrying a refused connection" do
      CrystalLLM::Provider.register(:transport, SpecTransportProvider)
      base = "http://127.0.0.1:#{TransportSpec.closed_port}"

      error = expect_raises(CrystalLLM::ConnectionError) do
        connection_to(base).post("chat/completions", JSON.parse("{}"))
      end
      error.cause.should be_a(Socket::ConnectError)
      error.provider.should eq("transport")
      error.timeout?.should be_false
      TransportSpec.delays.size.should eq(1)
    end

    it "retries a chat completion whose TLS connection fails" do
      with_broken_tls_server(1) do |port, accepted|
        tls_connection_to(port).post("chat/completions", JSON.parse("{}")).status.should eq(200)
        accepted.size.should eq(2)
      end
    end

    it "raises a ConnectionError after retrying a TLS failure" do
      with_broken_tls_server(9) do |port, accepted|
        error = expect_raises(CrystalLLM::ConnectionError) do
          tls_connection_to(port).post("chat/completions", JSON.parse("{}"))
        end
        error.cause.should be_a(OpenSSL::SSL::Error)
        error.provider.should eq("transport")
        error.timeout?.should be_false
        accepted.size.should eq(2)
      end
    end

    it "raises a ConnectionError after retrying a read timeout" do
      with_silent_server do |port, accepted|
        error = expect_raises(CrystalLLM::ConnectionError) do
          impatient_connection_to("http://127.0.0.1:#{port}").post("chat/completions", JSON.parse("{}"))
        end
        error.cause.should be_a(IO::TimeoutError)
        error.provider.should eq("transport")
        error.timeout?.should be_true
        accepted.size.should eq(2)
      end
    end

    it "raises a ConnectionError after retrying a connection that never opens" do
      with_silent_server do |port, accepted|
        error = expect_raises(CrystalLLM::ConnectionError) do
          impatient_connection_to("https://127.0.0.1:#{port}").post("chat/completions", JSON.parse("{}"))
        end
        error.cause.should be_a(CrystalLLM::Transport::OpenTimeoutError)
        error.provider.should eq("transport")
        error.timeout?.should be_true
        accepted.size.should eq(2)
      end
    end

    [429, 500, 503, 529].each do |status|
      it "honors millisecond retry delays for HTTP #{status}" do
        TransportSpec.with_server(failing_once(status, {"retry-after-ms" => "1500"})) do |base, requests|
          connection_to(base).post("chat/completions", JSON.parse("{}")).status.should eq(200)
          TransportSpec.delays.should eq([1.5])
          requests.size.should eq(2)
        end
      end
    end

    it "does not retry before an excessive millisecond delay has elapsed" do
      TransportSpec.with_server(always(529, {"retry-after-ms" => "6000"})) do |base, requests|
        expect_raises(CrystalLLM::OverloadedError) do
          connection_to(base, retry_max_interval: 5).post("chat/completions", JSON.parse("{}"))
        end
        requests.size.should eq(1)
      end
    end

    it "honors a RateLimit-Reset header" do
      TransportSpec.with_server(failing_once(500, {"RateLimit-Reset" => "3"})) do |base, _requests|
        connection_to(base).post("chat/completions", JSON.parse("{}")).status.should eq(200)
        TransportSpec.delays.should eq([3.0])
      end
    end
  end

  describe "requests by method" do
    it "retries a GET and a DELETE on their own" do
      TransportSpec.with_server(failing_once(500)) do |base, requests|
        connection_to(base).get("models").status.should eq(200)
        requests.map(&.method).should eq(%w[GET GET])
      end
      TransportSpec.with_server(failing_once(500)) do |base, requests|
        connection_to(base).delete("files/f").status.should eq(200)
        requests.map(&.method).should eq(%w[DELETE DELETE])
      end
    end

    %w[get delete].each do |verb|
      it "stops retrying a #{verb.upcase} once its chat is cancelled" do
        TransportSpec.with_server(always(500)) do |base, requests|
          connection = connection_to(base)
          cancelled = -> { raise CrystalLLM::CancelledError.new; nil }

          expect_raises(CrystalLLM::CancelledError) do
            CrystalLLM::Support::Cancellation.watch(cancelled) do
              verb == "get" ? connection.get("files/f") : connection.delete("files/f")
            end
          end
          requests.size.should eq(1)
        end
      end
    end

    it "sends a PATCH once" do
      TransportSpec.with_server(failing_once(500)) do |base, requests|
        expect_raises(CrystalLLM::ServerError) { connection_to(base).patch("files/f", JSON.parse("{}")) }
        requests.size.should eq(1)
      end
    end
  end

  describe "job-creating requests" do
    it "submits once when the first attempt fails with a server error" do
      TransportSpec.with_server(failing_once(500)) do |base, requests|
        expect_raises(CrystalLLM::ServerError) do
          connection_to(base, max_retries: 3).post("batches", JSON.parse("{}"), idempotent: false)
        end
        requests.size.should eq(1)
      end
    end

    it "submits once when the connection fails" do
      base = "http://127.0.0.1:#{TransportSpec.closed_port}"

      expect_raises(CrystalLLM::ConnectionError) do
        connection_to(base, max_retries: 3).post("batches", JSON.parse("{}"), idempotent: false)
      end
      TransportSpec.delays.should be_empty
    end
  end

  describe "a batch whose first submission fails" do
    it "is submitted once when the attempt times out" do
      with_silent_server do |port, accepted|
        expect_raises(CrystalLLM::ConnectionError) do
          impatient_connection_to("http://127.0.0.1:#{port}").post("batches", JSON.parse("{}"), idempotent: false)
        end
        accepted.size.should eq(1)
      end
    end

    it "is submitted once when the attempt fails with a TLS error" do
      with_broken_tls_server(1) do |port, accepted|
        expect_raises(CrystalLLM::ConnectionError) do
          tls_connection_to(port).post("batches", JSON.parse("{}"), idempotent: false)
        end
        accepted.size.should eq(1)
      end
    end
  end

  describe CrystalLLM::Transport::Retry do
    it "reads a retry header as a number, an HTTP date, or 0" do
      retry = CrystalLLM::Transport::Retry
      retry.header_seconds(nil).should be_nil
      retry.header_seconds("2.5").should eq(2.5)
      retry.header_seconds("12 seconds").should eq(12.0)
      retry.header_seconds("soon").should eq(0.0)
      retry.header_seconds(HTTP.format_time(Time.utc + 60.seconds)).not_nil!.should be_close(60.0, 2.0)
    end
  end
end
