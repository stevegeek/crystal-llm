# Spec helpers for MCP: the fixture server (spec/fixtures/mcp/server.cr),
# built once per run, and MCPStreams, a loopback Streamable HTTP server
# ported from spec/support/mcp_stream_server.rb @ ruby_llm 2.2.3.
require "digest/sha256"
require "http"
require "json"
require "socket"

module MCPSpec
  SOURCE = File.expand_path("../fixtures/mcp/server.cr", __DIR__)

  @@binary : String? = nil
  @@lock = Mutex.new

  # The path of the built fixture server, the stand-in for upstream's
  # `[RbConfig.ruby, server]`. Built into the temporary directory, keyed by
  # the source's digest, so concurrent runs share one build.
  def self.server : String
    @@lock.synchronize do
      @@binary ||= build
    end
  end

  # The command that runs the fixture server.
  def self.command : Array(String)
    [server]
  end

  # A stdio transport for the fixture server with *env*.
  def self.stdio(env : Hash(String, String) = {} of String => String, **options) : CrystalLLM::MCP::Stdio
    CrystalLLM::MCP::Stdio.new(command, **options, env: env)
  end

  private def self.build : String
    digest = Digest::SHA256.hexdigest(File.read(SOURCE))[0, 16]
    path = File.join(Dir.tempdir, "crystal_llm_mcp_spec_server_#{digest}")
    return path if File.exists?(path)

    partial = "#{path}.#{Process.pid}.#{Random.rand(1_000_000)}"
    error = IO::Memory.new
    status = Process.run("crystal", ["build", SOURCE, "-o", partial], output: error, error: error)
    raise "Could not build the MCP fixture server:\n#{error}" unless status.success?

    File.rename(partial, path)
    path
  end

  # Waits up to *seconds* for the block to return true.
  def self.eventually(seconds : Float64 = 5.0, & : -> Bool) : Bool
    deadline = Time.instant + seconds.seconds
    until yield
      return false if Time.instant > deadline

      sleep 0.02.seconds
    end
    true
  end
end

module MCPStreams
  # A request the server received: its HTTP verb, lowercased headers, and
  # JSON body.
  record Request, verb : String, headers : Hash(String, String), body : JSON::Any? do
    def rpc_method : String?
      body.try(&.as_h?).try(&.["method"]?).try(&.as_s?)
    end
  end

  # A loopback Streamable HTTP server for specs. Each connection is answered
  # by the block given to `new`, which receives the Request and a Reply.
  # Streams opened with `Reply#stream` stay open, so a spec can send events
  # down them, drop them, or end them as a server would.
  class Server
    getter url : String

    def initialize(&@respond : Request, Reply ->)
      @server = TCPServer.new("127.0.0.1", 0)
      @url = "http://127.0.0.1:#{@server.local_address.port}/mcp"
      @lock = Mutex.new
      @requests = [] of Request
      @streams = {} of TCPSocket => Request
      @sockets = [] of TCPSocket
      @closed = false
      spawn { accept }
    end

    def requests : Array(Request)
      @lock.synchronize { @requests.dup }
    end

    def requests_for(rpc_method : String) : Array(Request)
      requests.select { |request| request.rpc_method == rpc_method }
    end

    def open_streams : Int32
      @lock.synchronize { @streams.size }
    end

    def push(message) : Nil
      write_event("data: #{message.to_json}")
    end

    def write_event(event : String) : Nil
      stream_sockets.each { |socket| chunk(socket, "#{event}\n\n") }
    end

    def drop : Nil
      stream_sockets.each { |socket| close_socket(socket) }
    end

    def finish : Nil
      @lock.synchronize { @streams.dup }.each do |socket, request|
        id = request.body.try(&.as_h?).try(&.["id"]?)
        answer = {"jsonrpc" => "2.0", "id" => id, "result" => {"resultType" => "complete"}}
        chunk(socket, "data: #{answer.to_json}\n\n")
        write(socket, "0\r\n\r\n")
        close_socket(socket)
      end
    end

    def close : Nil
      @closed = true
      @server.close rescue nil
      @lock.synchronize { @sockets.dup }.each { |socket| close_socket(socket) }
    end

    def stream(socket : TCPSocket, request : Request, messages : Array) : Nil
      write(socket, "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nTransfer-Encoding: chunked\r\n\r\n")
      @lock.synchronize do
        @streams[socket] = request
        messages.each { |message| chunk(socket, "data: #{message.to_json}\n\n") }
      end
      begin
        socket.gets_to_end
      rescue IO::Error
        nil
      end
    ensure
      @lock.synchronize { @streams.delete(socket) }
    end

    private def stream_sockets : Array(TCPSocket)
      @lock.synchronize { @streams.keys }
    end

    private def chunk(socket : TCPSocket, data : String) : Nil
      write(socket, "#{data.bytesize.to_s(16)}\r\n#{data}\r\n")
    end

    # A client may close a stream as soon as it reads the answer, and the
    # fiber serving it then closes its end, so writes that follow find it
    # gone.
    protected def write(socket : TCPSocket, data : String) : Nil
      socket.write(data.to_slice)
      socket.flush
    rescue IO::Error
      nil
    end

    private def close_socket(socket : TCPSocket) : Nil
      socket.close unless socket.closed?
    rescue IO::Error
      nil
    end

    private def accept : Nil
      until @closed
        socket = @server.accept? || break
        @lock.synchronize { @sockets << socket }
        spawn { serve(socket) }
      end
    rescue IO::Error
      nil
    end

    private def serve(socket : TCPSocket) : Nil
      line = socket.gets || return
      verb = line.split.first? || return
      headers = read_headers(socket)
      length = headers["content-length"]?.try(&.to_i?) || 0
      body = if length > 0
               bytes = Bytes.new(length)
               socket.read_fully(bytes)
               JSON.parse(String.new(bytes))
             end
      request = Request.new(verb, headers, body)
      @lock.synchronize { @requests << request }
      @respond.call(request, Reply.new(self, socket, request))
    rescue IO::Error
      nil
    ensure
      close_socket(socket) if socket
    end

    private def read_headers(socket : TCPSocket) : Hash(String, String)
      headers = {} of String => String
      while (line = socket.gets(chomp: false)) && line != "\r\n"
        name, _, value = line.partition(':')
        headers[name.strip.downcase] = value.strip
      end
      headers
    end
  end

  # How the server answers one request.
  class Reply
    def initialize(@server : Server, @socket : TCPSocket, @request : Request)
    end

    # Answers with a JSON-RPC message: the request's id and *fields*.
    def json(fields : Hash | NamedTuple = {} of String => JSON::Any, *, status : Int32 = 200,
             headers : Hash(String, String) = {} of String => String) : Nil
      message = {"jsonrpc" => JSON::Any.new("2.0"),
                 "id"      => @request.body.try(&.as_h?).try(&.["id"]?) || JSON::Any.new(nil)}
      JSON.parse(fields.to_json).as_h.each { |key, value| message[key] = value }
      respond(status, message.to_json, headers.merge({"Content-Type" => "application/json"}))
    end

    def status(code : Int32, *, headers : Hash(String, String) = {} of String => String) : Nil
      respond(code, "", headers)
    end

    def stream(*messages) : Nil
      @server.stream(@socket, @request, messages.to_a)
    end

    private def respond(status : Int32, body : String, headers : Hash(String, String)) : Nil
      head = headers.merge({"Content-Length" => body.bytesize.to_s, "Connection" => "close"})
        .join { |name, value| "#{name}: #{value}\r\n" }
      @socket.write("HTTP/1.1 #{status} Status\r\n#{head}\r\n#{body}".to_slice)
      @socket.flush
    end
  end
end
