# ported from spec/ruby_llm/chat_stream_idle_timeout_spec.rb @ ruby_llm 2.2.3.
# ruby_llm streams from Anthropic against a raw local server; these examples
# stream from the fake provider against a local server, with timeouts scaled
# down (an idle timeout of 0.3 seconds, a request timeout of 1 second) so the
# suite stays fast.
# Not ported: the "with a persistent connection" variant of the shared
# examples (net_http_persistent is a Faraday adapter; the port has one
# adapter, so the shared examples run once).

require "./spec_helper"
require "./support/chat_helpers"

module ChatStreamIdleTimeoutSpec
  PRIMARY = "fake-1"

  # The requests the running server has received.
  class_property recorded = [] of TransportSpec::Request

  # The idle and request timeouts of the examples, in seconds.
  IDLE    = 0.3
  TIMEOUT =   1

  def self.start_events(io : IO) : Nil
    io << "data: " << {model: PRIMARY, content: ""}.to_json << "\n\n"
  end

  def self.text_event(io : IO, text : String) : Nil
    io << "data: " << {model: PRIMARY, content: text}.to_json << "\n\n"
  end

  def self.end_events(io : IO) : Nil
    io << "data: " << {usage: {input: 7, output: 3}, finish_reason: "stop"}.to_json << "\n\n"
    io << "data: [DONE]\n\n"
  end

  # Serves every request with *respond*, which gets the response and the
  # model the request asked for; records the models asked for. A handler
  # that never answers is let go when the example ends.
  def self.serve(requests : Array(String), &respond : HTTP::Server::Response, String ->) : Proc(HTTP::Server::Context, Int32, Nil)
    ->(context : HTTP::Server::Context, count : Int32) do
      # The server helper has read the body into its record already.
      body = JSON.parse(recorded[count - 1].body)
      model = body["model"]?.try(&.as_s?) || ""
      requests << model
      context.response.content_type = "text/event-stream"
      respond.call(context.response, model)
      nil
    end
  end

  def self.answer(response : HTTP::Server::Response, text : String) : Nil
    unless text.empty?
      start_events(response)
      text_event(response, text)
    end
    end_events(response)
    response.flush
  end

  # A handler that accepts the request and never answers.
  def self.silent(release : Channel(Nil)) : Proc(HTTP::Server::Response, String, Nil)
    ->(_response : HTTP::Server::Response, _model : String) do
      select
      when release.receive?
      when timeout(5.seconds)
      end
      nil
    end
  end

  # Runs a local server answering with *handler*, and yields a context
  # configured for it.
  def self.with_server(handler, release : Channel(Nil), *, idle : Float64? = IDLE, timeout : Int32 = TIMEOUT,
                       retries : Int32 = 0, & : CrystalLLM::Context ->) : Nil
    TransportSpec.with_server(handler) do |base, requests|
      self.recorded = requests
      ChatSpec.configure("#{base}/v1")
      context = CrystalLLM.context do |config|
        config.request_timeout = timeout
        config.stream_idle_timeout = idle
        config.max_retries = retries
        config.retry_interval = 0.01
      end
      begin
        yield context
      ensure
        release.close
      end
    end
  end

  # How many seconds the block took, and what it returned or raised.
  def self.timed(& : -> CrystalLLM::Message) : {Float64, CrystalLLM::Message | CrystalLLM::Error}
    started = Time.instant
    outcome = begin
      yield
    rescue error : CrystalLLM::Error
      error
    end
    {(Time.instant - started).total_seconds, outcome}
  end

  def self.stream(chat : CrystalLLM::Chat) : {Float64, CrystalLLM::Message | CrystalLLM::Error}
    timed { chat.ask("Hi") { |_chunk| nil } }
  end

  def self.timeout_error?(outcome) : Bool
    outcome.is_a?(CrystalLLM::ConnectionError) && outcome.timeout?
  end
end

private alias IdleSpec = ChatStreamIdleTimeoutSpec

describe CrystalLLM::Chat do
  describe "an idle timeout" do
    it "times out a provider that accepts the request and never answers" do
      release = Channel(Nil).new
      requests = [] of String
      handler = IdleSpec.serve(requests, &IdleSpec.silent(release))
      IdleSpec.with_server(handler, release) do |context|
        chat = context.chat(model: IdleSpec::PRIMARY, provider: :fake)

        seconds, error = IdleSpec.stream(chat)

        IdleSpec.timeout_error?(error).should be_true
        seconds.should be < IdleSpec::TIMEOUT
      end
    end

    it "times out a stream that goes quiet after its first chunk" do
      release = Channel(Nil).new
      requests = [] of String
      handler = IdleSpec.serve(requests) do |response, _model|
        IdleSpec.start_events(response)
        IdleSpec.text_event(response, "Hel")
        response.flush
        select
        when release.receive?
        when timeout(5.seconds)
        end
      end
      IdleSpec.with_server(handler, release) do |context|
        chat = context.chat(model: IdleSpec::PRIMARY, provider: :fake)

        seconds, error = IdleSpec.stream(chat)

        IdleSpec.timeout_error?(error).should be_true
        seconds.should be < IdleSpec::TIMEOUT
      end
    end

    it "lets a slow stream run past it while chunks keep coming" do
      release = Channel(Nil).new
      requests = [] of String
      handler = IdleSpec.serve(requests) do |response, _model|
        IdleSpec.start_events(response)
        response.flush
        6.times do |index|
          sleep (IdleSpec::IDLE / 2).seconds
          IdleSpec.text_event(response, index.to_s)
          response.flush
        end
        IdleSpec.answer(response, "")
      end
      IdleSpec.with_server(handler, release) do |context|
        chat = context.chat(model: IdleSpec::PRIMARY, provider: :fake)

        seconds, reply = IdleSpec.stream(chat)

        reply.as(CrystalLLM::Message).content.should eq("012345")
        seconds.should be >= IdleSpec::IDLE * 3
      end
    end
  end

  it "moves on to the fallback at once when the provider sends nothing" do
    release = Channel(Nil).new
    requests = [] of String
    silent = IdleSpec.silent(release)
    handler = IdleSpec.serve(requests) do |response, model|
      model.starts_with?(IdleSpec::PRIMARY) ? silent.call(response, model) : IdleSpec.answer(response, "From the fallback")
    end
    IdleSpec.with_server(handler, release, retries: 3) do |context|
      chat = context.chat(model: IdleSpec::PRIMARY, provider: :fake).with_fallbacks("fake-2")

      seconds, reply = IdleSpec.stream(chat)

      reply.as(CrystalLLM::Message).content.should eq("From the fallback")
      requests.should eq([IdleSpec::PRIMARY, "fake-2"])
      seconds.should be < IdleSpec::TIMEOUT
    end
  end

  it "leaves streams to the request timeout when it is not set" do
    release = Channel(Nil).new
    requests = [] of String
    handler = IdleSpec.serve(requests, &IdleSpec.silent(release))
    IdleSpec.with_server(handler, release, idle: nil, timeout: 1) do |context|
      seconds, error = IdleSpec.stream(context.chat(model: IdleSpec::PRIMARY, provider: :fake))

      IdleSpec.timeout_error?(error).should be_true
      seconds.should be >= 1
    end
  end

  it "leaves requests that do not stream to the request timeout" do
    release = Channel(Nil).new
    requests = [] of String
    handler = IdleSpec.serve(requests, &IdleSpec.silent(release))
    IdleSpec.with_server(handler, release, idle: 0.2, timeout: 1) do |context|
      chat = context.chat(model: IdleSpec::PRIMARY, provider: :fake)

      seconds, error = IdleSpec.timed { chat.ask("Hi") }

      IdleSpec.timeout_error?(error).should be_true
      seconds.should be >= 1
    end
  end
end
