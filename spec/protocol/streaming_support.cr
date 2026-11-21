# Shared by the streaming specs: protocols that open up the private helpers
# of `Protocol::Streaming`, a speech protocol that streams, and a server
# that sends a response in chosen pieces and can drop the connection.
require "socket"
require "../spec_helper"
require "../support/fake_provider"

# `FakeLLM::Chat` with the private streaming helpers made callable.
class StreamingSpecChat < FakeLLM::Chat
  def spec_on_data(progress : CrystalLLM::Transport::StreamProgress,
                   state : CrystalLLM::Protocol::Streaming::StreamState,
                   &handler : Hash(String, JSON::Any) ->) : CrystalLLM::Transport::OnData
    build_on_data_handler(progress, state, &handler)
  end

  def spec_handle_sse(chunk : Bytes, parser : CrystalLLM::Transport::EventStreamParser,
                      env : CrystalLLM::Transport::Env, progress : CrystalLLM::Transport::StreamProgress,
                      &handler : Hash(String, JSON::Any) ->) : Nil
    handle_sse(chunk, parser, env, progress, &handler)
  end

  def spec_build_stream_error_response(parsed : JSON::Any, env : CrystalLLM::Transport::Env,
                                       status : Int32?) : CrystalLLM::Transport::Response
    build_stream_error_response(parsed, env, status)
  end

  def spec_raise_stream_error(raw : String, parsed : JSON::Any, env : CrystalLLM::Transport::Env) : Nil
    raise_stream_error(raw, parsed, env)
  end

  def spec_handle_failed_response(chunk : Bytes, buffer : IO::Memory, env : CrystalLLM::Transport::Env) : Nil
    handle_failed_response(chunk, buffer, env)
  end

  def spec_raise_stream_failure(state : CrystalLLM::Protocol::Streaming::StreamState,
                                env : CrystalLLM::Transport::Env) : Nil
    raise_stream_failure(state, env)
  end

  def spec_parse_streaming_error(data : String) : {Int32?, String?}?
    parse_streaming_error(data)
  end
end

# A protocol that reads stream errors as the base class does.
class StreamingSpecPlainChat < CrystalLLM::Protocol
  def spec_parse_streaming_error(data : String) : {Int32?, String?}?
    parse_streaming_error(data)
  end
end

# Holds back a last piece of text, which `stream_remainder` delivers.
class StreamingSpecRemainderChat < FakeLLM::Chat
  def stream_remainder : CrystalLLM::Chunk?
    CrystalLLM::Chunk.new(role: "assistant", content: " (held back)")
  end
end

# A protocol whose speech endpoint streams audio.
class StreamingSpecSpeech < FakeLLM::Chat
  def render_speech_payload(input : String, *, model : String?, voice : String?, format : String?,
                            provider_options : Payload = Payload.new) : Body
    compact(json(model: model, input: input, voice: voice, format: format)).merge(provider_options)
  end

  def speech_url(*, model : String?) : String
    "speech"
  end

  def parse_speech_response(response : CrystalLLM::Transport::Response, *, model : String?, voice : String?,
                            format : String?) : CrystalLLM::Speech
    CrystalLLM::Speech.new(data: response.body_bytes, model: model, voice: voice, format: format || "mp3",
      mime_type: "audio/mpeg")
  end

  def stream_speech(payload : Body, *, model : String?, voice : String?, format : String?,
                    &block : CrystalLLM::SpeechChunk ->) : CrystalLLM::Speech
    stream_speech_response(speech_url(model: model), payload, model: model, voice: voice, format: format, &block)
  end
end

# A protocol that renders speech but does not stream it.
class StreamingSpecSilentSpeech < FakeLLM::Chat
  def render_speech_payload(input : String, *, model : String?, voice : String?, format : String?,
                            provider_options : Payload = Payload.new) : Body
    json(input: input)
  end
end

module StreamingSpec
  alias Env = CrystalLLM::Transport::Env
  alias StreamState = CrystalLLM::Protocol::Streaming::StreamState
  alias StreamProgress = CrystalLLM::Transport::StreamProgress

  LIMIT = CrystalLLM::Protocol::Streaming::MAX_JSON_BODY_BYTES

  # A response sent as chunked pieces, each flushed on its own. With *drop*
  # the connection closes before the body ends.
  record Script, pieces : Array(String), status : Int32 = 200, content_type : String = "text/event-stream",
    drop : Bool = false

  def self.messages : Array(CrystalLLM::Message)
    [FakeLLM.user("Hi")]
  end

  # A protocol that talks to nothing, for examples that call one helper.
  def self.protocol(config : CrystalLLM::Configuration = FakeLLM.config) : StreamingSpecChat
    StreamingSpecChat.new(FakeLLM::Provider.new(config), FakeLLM.model)
  end

  # An environment as the adapter hands it to `on_data`.
  def self.env(status : Int32? = 200) : Env
    TransportSpec.env(status: status, headers: {"Content-Type" => "text/event-stream"})
  end

  # Feeds reads to a handler built by the protocol, and keeps what it saw.
  class Feed
    getter state = StreamState.new
    getter progress = StreamProgress.new
    getter events = [] of Hash(String, JSON::Any)
    getter protocol : StreamingSpecChat
    @on_data : CrystalLLM::Transport::OnData

    def initialize(@protocol : StreamingSpecChat = StreamingSpec.protocol)
      events = @events
      @on_data = @protocol.spec_on_data(@progress, @state) { |event| events << event }
    end

    def read(text : String | Bytes, env : Env = StreamingSpec.env) : Nil
      @on_data.call(text.to_slice, 0_i64, env)
    end

    # The text of each delivered event, as `build_chunk` reads it.
    def contents : Array(String?)
      @events.map { |event| @protocol.build_chunk(event).content }
    end
  end

  # Streams a chat completion through *provider*.
  def self.complete(provider : FakeLLM::Provider, **options, &block : CrystalLLM::Chunk ->) : CrystalLLM::Message
    provider.complete(messages, **options, tools: FakeLLM.tools, temperature: nil, model: FakeLLM.model, &block)
  end

  # :ditto:
  def self.complete(provider : FakeLLM::Provider, **options) : CrystalLLM::Message
    complete(provider, **options) { |_chunk| nil }
  end

  # Runs a server on 127.0.0.1 that answers the nth connection with the nth
  # of *scripts* (the last one again once they run out), and yields a
  # provider configured for it and the number of requests received.
  def self.with_scripted_server(scripts : Array(Script), *, max_retries : Int32 = 1,
                                & : FakeLLM::Provider, -> Int32 ->) : Nil
    server = TCPServer.new("127.0.0.1", 0)
    count = 0
    spawn do
      while socket = server.accept?
        count += 1
        script = scripts[{count, scripts.size}.min - 1]
        spawn(serve(socket, script))
      end
    end
    config = FakeLLM.config("http://127.0.0.1:#{server.local_address.port}/v1")
    config.max_retries = max_retries
    begin
      yield FakeLLM::Provider.new(config), -> { count }
    ensure
      server.close
    end
  end

  private def self.serve(socket : TCPSocket, script : Script) : Nil
    read_request(socket)
    socket << "HTTP/1.1 " << script.status << " Scripted\r\n"
    socket << "Content-Type: " << script.content_type << "\r\n"
    socket << "Connection: close\r\nTransfer-Encoding: chunked\r\n\r\n"
    script.pieces.each do |piece|
      socket << piece.bytesize.to_s(16) << "\r\n" << piece << "\r\n"
      socket.flush
      Fiber.yield
    end
    socket << "0\r\n\r\n" unless script.drop
    socket.flush
  rescue IO::Error
    nil
  ensure
    socket.close
  end

  private def self.read_request(socket : TCPSocket) : Nil
    length = 0
    while line = socket.gets
      break if line.empty?

      name, _, value = line.partition(':')
      length = value.strip.to_i if name.downcase == "content-length"
    end
    socket.skip(length)
  end
end
