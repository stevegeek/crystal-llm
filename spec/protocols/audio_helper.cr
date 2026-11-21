# Audio for the specs of the speech and transcription providers, and a local
# WebSocket server to stream it to.
require "http/server"
require "../spec_helper"
require "../support/fake_provider"

module AudioSpec
  # A WAV file of *seconds* of silence: mono 16-bit PCM unless told
  # otherwise.
  def self.wav(seconds : Float64 = 0.5, *, sample_rate : Int32 = 16_000, channels : Int32 = 1,
               bits_per_sample : Int32 = 16, encoding : Int32 = 1) : Bytes
    block = channels * bits_per_sample // 8
    data = Bytes.new((seconds * sample_rate).to_i * block)
    io = IO::Memory.new
    io << "RIFF"
    io.write_bytes((36 + data.size).to_u32, IO::ByteFormat::LittleEndian)
    io << "WAVEfmt "
    io.write_bytes(16_u32, IO::ByteFormat::LittleEndian)
    io.write_bytes(encoding.to_u16, IO::ByteFormat::LittleEndian)
    io.write_bytes(channels.to_u16, IO::ByteFormat::LittleEndian)
    io.write_bytes(sample_rate.to_u32, IO::ByteFormat::LittleEndian)
    io.write_bytes((sample_rate * block).to_u32, IO::ByteFormat::LittleEndian)
    io.write_bytes(block.to_u16, IO::ByteFormat::LittleEndian)
    io.write_bytes(bits_per_sample.to_u16, IO::ByteFormat::LittleEndian)
    io << "data"
    io.write_bytes(data.size.to_u32, IO::ByteFormat::LittleEndian)
    io.write(data)
    io.to_slice
  end

  # The same audio as an attachment.
  def self.attachment(content : Bytes = wav, filename : String = "ruby.wav") : CrystalLLM::Attachment
    CrystalLLM::Attachment.new(IO::Memory.new(content), filename: filename)
  end

  # Writes *content* to a file named ruby.wav and yields its path.
  def self.with_file(content : Bytes = wav, & : String ->) : Nil
    directory = File.tempname("crystal-llm-audio")
    Dir.mkdir(directory)
    path = File.join(directory, "ruby.wav")
    begin
      File.write(path, content)
      yield path
    ensure
      File.delete?(path)
      Dir.delete?(directory)
    end
  end

  # What a WebSocket server saw: the resource and headers each connection
  # opened with, and the text and binary messages it received.
  class Session
    getter resources = [] of String
    getter headers = [] of HTTP::Headers
    getter texts = [] of String
    getter binary = IO::Memory.new
  end

  # Runs a WebSocket server on 127.0.0.1 that hands each text message to
  # *on_text* with the socket to answer on, and yields its HTTP base URL and
  # what it saw.
  def self.with_websocket(on_text : Proc(HTTP::WebSocket, String, Session, Nil), & : String, Session ->) : Nil
    session = Session.new
    handler = HTTP::WebSocketHandler.new do |socket, context|
      session.resources << context.request.resource
      session.headers << context.request.headers
      socket.on_binary { |message| session.binary.write(message) }
      socket.on_message do |message|
        session.texts << message
        on_text.call(socket, message, session)
      end
    end
    server = HTTP::Server.new([handler])
    address = server.bind_tcp("127.0.0.1", 0)
    spawn { server.listen }
    Fiber.yield
    begin
      yield "http://127.0.0.1:#{address.port}", session
    ensure
      server.close
    end
  end

  # The query parameters of *url*, in order.
  def self.query(url : String) : Array({String, String})
    pairs = [] of {String, String}
    URI::Params.parse(URI.parse(url).query.to_s) { |name, value| pairs << {name, value} }
    pairs
  end

  # A JSON object literal as a payload.
  def self.options(text : String) : Hash(String, JSON::Any)
    JSON.parse(text).as_h
  end

  # A parsed response, as a protocol receives one.
  def self.response(body) : CrystalLLM::Transport::Response
    CrystalLLM::Transport::Response.new(status: 200,
      body: body.is_a?(String) ? body : CrystalLLM::Support::JSONValue.any(body))
  end

  # Runs an HTTP server on 127.0.0.1 that answers the nth request with the
  # nth of *replies* (the last one again once they run out), and yields its
  # base URL and the requests received so far.
  def self.with_base(*replies : FakeLLM::Reply, & : String, Array(TransportSpec::Request) ->) : Nil
    handler = ->(context : HTTP::Server::Context, count : Int32) do
      reply = replies[{count, replies.size}.min - 1]
      context.response.status_code = reply.status
      context.response.content_type = reply.content_type
      reply.headers.each { |name, value| context.response.headers[name] = value }
      context.response.write(reply.body.to_slice)
    end
    TransportSpec.with_server(handler) { |base, requests| yield base, requests }
  end
end
