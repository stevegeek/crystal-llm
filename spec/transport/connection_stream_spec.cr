# Crystal-only: streamed response bodies (`on_data`) of Transport::Connection.

require "../spec_helper"
require "../support/transport_helpers"

# A request posted with `stream: true` and an `on_data` callback receives its
# response body in pieces. ruby_llm covers this through its protocols; these
# specs cover the part the transport plays.
private alias Connection = CrystalLLM::Transport::Connection
private alias Env = CrystalLLM::Transport::Env
private alias StreamProgress = CrystalLLM::Transport::StreamProgress

private def connection_to(base : String, *, max_retries : Int32 = 1,
                          idle : Float64? = nil) : Connection
  config = TransportSpec.config("#{base}/v1")
  config.max_retries = max_retries
  config.stream_idle_timeout = idle
  Connection.new(SpecTransportProvider.new(config), config)
end

# Sends each event on its own, flushing in between.
private def streaming(events : Array(String))
  ->(context : HTTP::Server::Context, _count : Int32) do
    context.response.content_type = "text/event-stream"
    events.each do |event|
      context.response.print(event)
      context.response.flush
    end
  end
end

describe CrystalLLM::Transport::Connection do
  describe "streaming" do
    it "hands the body to on_data in pieces, with the bytes received and the response so far" do
      TransportSpec.with_server(streaming(["data: one\n\n", "data: two\n\n"])) do |base, _requests|
        chunks = [] of String
        totals = [] of Int64
        statuses = [] of Int32?
        types = [] of String?
        response = connection_to(base).post("chat/completions", JSON.parse("{}"), stream: true) do |request|
          request.options.on_data = ->(chunk : Bytes, received : Int64, env : Env) do
            chunks << String.new(chunk)
            totals << received
            statuses << env.status
            types << env.response_headers.try(&.["Content-Type"]?)
            nil
          end
        end

        chunks.join.should eq("data: one\n\ndata: two\n\n")
        totals.last.should eq(22)
        statuses.uniq.should eq([200])
        types.uniq.should eq(["text/event-stream"])
        response.status.should eq(200)
        response.body.should eq("")
        response.stream_response?.should be_false
      end
    end

    it "feeds an event stream parser" do
      TransportSpec.with_server(streaming(["data: {\"n\":1}\n\nda", "ta: {\"n\":2}\n\n"])) do |base, _requests|
        parser = CrystalLLM::Transport::EventStreamParser.new
        events = [] of String
        connection_to(base).post("chat/completions", JSON.parse("{}"), stream: true) do |request|
          request.options.on_data = ->(chunk : Bytes, _received : Int64, _env : Env) do
            parser.feed(chunk) { |_type, data, _id| events << data }
          end
        end

        events.should eq([%({"n":1}), %({"n":2})])
      end
    end

    it "streams a binary body untouched" do
      audio = Bytes[0xFF, 0x00, 0x80, 0xFE]
      handler = ->(context : HTTP::Server::Context, _count : Int32) do
        context.response.content_type = "audio/mpeg"
        context.response.write(audio)
      end
      TransportSpec.with_server(handler) do |base, _requests|
        received = IO::Memory.new
        connection_to(base).post("audio/speech", JSON.parse("{}"), stream: true) do |request|
          request.options.on_data = ->(chunk : Bytes, _received : Int64, _env : Env) { received.write(chunk) }
        end

        received.to_slice.should eq(audio)
      end
    end

    it "hands a failed response to on_data with its status, then raises the mapped error" do
      handler = ->(context : HTTP::Server::Context, _count : Int32) do
        TransportSpec.json(context, 429, %({"error":{"message":"slow down"}}))
      end
      TransportSpec.with_server(handler) do |base, _requests|
        seen = [] of {Int32?, String}

        expect_raises(CrystalLLM::RateLimitError) do
          connection_to(base, max_retries: 0).post("chat/completions", JSON.parse("{}"), stream: true) do |request|
            request.options.on_data = ->(chunk : Bytes, _received : Int64, env : Env) do
              seen << {env.status, String.new(chunk)}
              nil
            end
          end
        end
        seen.should eq([{429, %({"error":{"message":"slow down"}})}])
      end
    end

    it "raises the error the caller stored for a failed stream, whose body was consumed" do
      handler = ->(context : HTTP::Server::Context, _count : Int32) do
        TransportSpec.json(context, 400, %({"error":{"message":"the prompt is too long: 9 tokens"}}))
      end
      TransportSpec.with_server(handler) do |base, _requests|
        buffer = IO::Memory.new

        expect_raises(CrystalLLM::ContextLengthExceededError, "the prompt is too long: 9 tokens") do
          connection_to(base).post("chat/completions", JSON.parse("{}"), stream: true) do |request|
            request.options.on_data = ->(chunk : Bytes, _received : Int64, _env : Env) { buffer.write(chunk) }
            request.options.stream_failure = ->(env : Env) do
              env.streaming_error_response = env.merge(body: JSON.parse(buffer.to_s)).response
              nil
            end
          end
        end
      end
    end

    it "retries a stream that failed before it delivered, starting its state over" do
      handler = ->(context : HTTP::Server::Context, count : Int32) do
        if count == 1
          TransportSpec.json(context, 503, %({"error":{"message":"unavailable"}}))
        else
          context.response.content_type = "text/event-stream"
          context.response.print("data: ok\n\n")
        end
      end
      TransportSpec.with_server(handler) do |base, requests|
        resets = 0
        chunks = [] of String
        progress = StreamProgress.new
        connection_to(base).post("chat/completions", JSON.parse("{}"), stream: true) do |request|
          request.options.stream_progress = progress
          request.options.stream_reset = -> { resets += 1; chunks.clear; nil }
          request.options.on_data = ->(chunk : Bytes, _received : Int64, env : Env) do
            if env.status == 200
              progress.started = true
              chunks << String.new(chunk)
            end
            nil
          end
        end

        requests.size.should eq(2)
        resets.should eq(2)
        chunks.should eq(["data: ok\n\n"])
      end
    end

    it "does not retry a stream that failed after it delivered" do
      handler = ->(context : HTTP::Server::Context, _count : Int32) do
        context.response.content_type = "text/event-stream"
        context.response.print("data: partial\n\n")
        context.response.flush
      end
      TransportSpec.with_server(handler) do |base, requests|
        progress = StreamProgress.new

        expect_raises(CrystalLLM::ServerError, "stream broke") do
          connection_to(base, max_retries: 3).post("chat/completions", JSON.parse("{}"), stream: true) do |request|
            request.options.stream_progress = progress
            request.options.on_data = ->(_chunk : Bytes, _received : Int64, _env : Env) do
              progress.started = true
              raise CrystalLLM::ServerError.new("stream broke")
            end
          end
        end
        requests.size.should eq(1)
      end
    end

    it "retries an error raised while reading before anything was delivered" do
      TransportSpec.with_server(streaming(["data: x\n\n"])) do |base, requests|
        attempts = 0
        connection_to(base, max_retries: 2).post("chat/completions", JSON.parse("{}"), stream: true) do |request|
          request.options.on_data = ->(_chunk : Bytes, _received : Int64, _env : Env) do
            attempts += 1
            raise CrystalLLM::OverloadedError.new("overloaded") if attempts == 1
            nil
          end
        end

        requests.size.should eq(2)
      end
    end

    it "leaves a network error the caller's block raised as it is" do
      TransportSpec.with_server(streaming(["data: x\n\n"])) do |base, requests|
        progress = StreamProgress.new
        raised = IO::Error.new("the caller's own failure")

        error = expect_raises(IO::Error, "the caller's own failure") do
          connection_to(base, max_retries: 3).post("chat/completions", JSON.parse("{}"), stream: true) do |request|
            request.options.stream_progress = progress
            request.options.on_data = ->(_chunk : Bytes, _received : Int64, _env : Env) do
              progress.started = true
              progress.callback_error = raised
              raise raised
            end
          end
        end
        error.should be(raised)
        requests.size.should eq(1)
      end
    end

    it "fails with a timeout when a stream goes longer than stream_idle_timeout without a byte" do
      CrystalLLM::Provider.register(:transport, SpecTransportProvider)
      release = Channel(Nil).new
      handler = ->(context : HTTP::Server::Context, _count : Int32) do
        context.response.content_type = "text/event-stream"
        context.response.print("data: first\n\n")
        context.response.flush
        release.receive
      end
      TransportSpec.with_server(handler) do |base, _requests|
        chunks = [] of String
        progress = StreamProgress.new

        error = expect_raises(CrystalLLM::ConnectionError) do
          connection_to(base, idle: 0.2).post("chat/completions", JSON.parse("{}"), stream: true) do |request|
            request.options.stream_progress = progress
            request.options.on_data = ->(chunk : Bytes, _received : Int64, _env : Env) do
              progress.started = true
              chunks << String.new(chunk)
              nil
            end
          end
        end
        release.send(nil)

        error.timeout?.should be_true
        error.cause.should be_a(IO::TimeoutError)
        error.provider.should eq("transport")
        chunks.should eq(["data: first\n\n"])
      end
    end

    it "leaves requests that do not stream to request_timeout" do
      release = Channel(Nil).new
      handler = ->(context : HTTP::Server::Context, _count : Int32) do
        select
        when release.receive
        when timeout(400.milliseconds)
        end
        TransportSpec.json(context, 200, "{}")
      end
      TransportSpec.with_server(handler) do |base, _requests|
        connection_to(base, idle: 0.1).post("chat/completions", JSON.parse("{}")).status.should eq(200)
      end
    end
  end
end
