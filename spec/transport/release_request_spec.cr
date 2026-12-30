# ported from spec/ruby_llm/transport/release_request_spec.rb and
# connection_release_spec.rb @ ruby_llm 2.3.0.

require "../spec_helper"
require "../support/transport_helpers"

private alias ReleaseRequest = CrystalLLM::Transport::ReleaseRequest
private alias Connection = CrystalLLM::Transport::Connection
private alias Env = CrystalLLM::Transport::Env

private def keeps_no_request?(env : Env) : Bool
  env.request_body.nil? && env.request_headers.empty? && env.request.provider.nil? &&
    env.request.signer.nil? && env.request.on_data.nil? && !env.inspect.includes?("sk-secret-key")
end

private def answering(status : Int32)
  ->(context : HTTP::Server::Context, _count : Int32) do
    if context.request.headers["Accept"]? == "text/event-stream"
      context.response.content_type = "text/event-stream"
      context.response.print("data: {}\n\n")
    else
      TransportSpec.json(context, status, %({"ok":true}))
    end
  end
end

private def transport(base : String) : Connection
  config = TransportSpec.config("#{base}/v1")
  config.spec_transport_api_key = "sk-secret-key"
  config.max_retries = 0
  Connection.new(TransportSpec.provider(config), config)
end

describe CrystalLLM::Transport::ReleaseRequest do
  it "clears everything the request held" do
    env = Env.new("post", URI.parse("http://127.0.0.1/"), request_body: "prompt",
      request_headers: HTTP::Headers{"x-api-key" => "secret-key"})
    env.request.on_data = ->(_chunk : Bytes, _received : Int64, _env : Env) { nil }
    env.request.signer = ->(_env : Env) { {} of String => String? }
    env.request.provider = TransportSpec.provider(TransportSpec.config)

    ReleaseRequest.release(env).should be(env)
    keeps_no_request?(env).should be_true
  end

  it "releases a response and hands it back" do
    env = Env.new("post", URI.parse("http://127.0.0.1/"), request_body: "prompt", status: 500, body: "provider error")
    response = env.response

    ReleaseRequest.release(response).should be(response)
    env.request_body.should be_nil
    response.body.should eq("provider error")
  end

  it "accepts an error without a response" do
    ReleaseRequest.release(nil).should be_nil
  end

  it "drops the key from an error raised through it" do
    app = SpecApp.new do |env, _|
      env.status = 401
      raise CrystalLLM::UnauthorizedError.new("no", response: env.response)
    end
    env = Env.new("get", URI.parse("http://127.0.0.1/"), request_headers: HTTP::Headers{"x-goog-api-key" => "secret-key"})

    error = expect_raises(CrystalLLM::UnauthorizedError) { ReleaseRequest.new(app).call(env) }
    error.response.not_nil!.env.request_headers.should be_empty
  end

  it "leaves a successful request alone" do
    app = SpecApp.new do |env, _|
      env.status = 200
      env.response
    end
    env = Env.new("get", URI.parse("http://127.0.0.1/"), request_headers: HTTP::Headers{"x-goog-api-key" => "secret-key"})

    ReleaseRequest.new(app).call(env).env.request_headers["x-goog-api-key"].should eq("secret-key")
  end
end

describe CrystalLLM::Transport::Connection do
  describe "releasing the request" do
    it "returns a response that keeps no copy of the request body" do
      TransportSpec.with_server(answering(200)) do |base, _requests|
        payload = JSON.parse(%({"messages":[{"role":"user","content":"#{"history " * 1000}"}]}))
        response = transport(base).post("chat/completions", payload)

        response.env.request_body.should be_nil
        response.status.should eq(200)
        response.body.should eq(JSON.parse(%({"ok":true})))
      end
    end

    it "lets go of the streaming callback once the stream ends" do
      TransportSpec.with_server(answering(200)) do |base, _requests|
        chunks = [] of String
        response = transport(base).post("chat/completions", JSON.parse("{}"), stream: true) do |request|
          request.headers["Accept"] = "text/event-stream"
          request.options.on_data = ->(chunk : Bytes, _received : Int64, _env : Env) { chunks << String.new(chunk); nil }
        end

        chunks.join.should eq("data: {}\n\n")
        response.env.request.on_data.should be_nil
      end
    end

    it "returns responses to every verb without the request headers or options" do
      TransportSpec.with_server(answering(200)) do |base, _requests|
        connection = transport(base)
        responses = [connection.post("chat/completions", JSON.parse(%({"model":"m"}))), connection.get("models"),
                     connection.patch("files/f", JSON.parse("{}")), connection.delete("files/f")]

        responses.map { |response| keeps_no_request?(response.env) }.should eq([true, true, true, true])
      end
    end

    it "raises the original error when its response was built by hand" do
      TransportSpec.with_server(answering(200)) do |base, _requests|
        error = CrystalLLM::ServerError.new("stream failed", response: http_response(500, "provider error"))

        raised = expect_raises(CrystalLLM::ServerError) do
          transport(base).post("chat/completions", JSON.parse("{}")) { |_request| raise error }
        end
        raised.should be(error)
      end
    end

    it "drops the key from an error the library raises for a malformed answer" do
      malformed = ->(context : HTTP::Server::Context, _count : Int32) { TransportSpec.json(context, 200, "{") }
      TransportSpec.with_server(malformed) do |base, _requests|
        error = expect_raises(CrystalLLM::Error) { transport(base).get("models") }

        error.response.not_nil!.env.request_headers.should be_empty
      end
    end

    it "raises an error whose response keeps no request when the provider refuses it" do
      TransportSpec.with_server(answering(401)) do |base, _requests|
        error = expect_raises(CrystalLLM::UnauthorizedError) do
          transport(base).post("chat/completions", JSON.parse(%({"input":"private prompt"})))
        end
        keeps_no_request?(error.response.not_nil!.env).should be_true
      end
    end
  end
end
