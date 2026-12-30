# ported from spec/ruby_llm/mcp/http_spec.rb @ ruby_llm 2.3.0
#
# Not ported, since they specify Faraday and its adapters: a session header
# an adapter passes late or without a response object, a pooled adapter, the
# frozen or binary Strings an event parser keeps, and the options
# async-http-faraday reads its timeouts from. What those options are for, a
# subscription that outlasts the timeout, is specified over a real
# connection. Fibers replace the reactor and thread counts of the examples
# with many listeners.
require "../spec_helper"
require "../support/mcp_helpers"
require "base64"
require "http/server"

# Upstream stubs https://mcp.example.com with WebMock. These specs send the
# same requests to a server on 127.0.0.1 instead, so error messages name
# that host.
module HTTPSpec
  alias Message = CrystalLLM::MCP::Transport::Message
  alias MCPHTTP = CrystalLLM::MCP::HTTP

  JSON_HEADERS = {"Content-Type" => "application/json"}
  EVENTS       = {"Content-Type" => "text/event-stream"}

  def self.any(value) : JSON::Any
    JSON.parse(value.to_json)
  end

  def self.hash(value) : Message
    any(value).as_h
  end

  def self.base64(value : String) : String
    "=?base64?#{Base64.strict_encode(value)}?="
  end

  # A request the stub server received.
  record Sent, verb : String, headers : ::HTTP::Headers, body : String do
    def json : Message?
      JSON.parse(body).as_h?
    rescue JSON::ParseException
      nil
    end

    def rpc_method : String?
      json.try(&.["method"]?).try(&.as_s?)
    end

    def id : JSON::Any?
      json.try(&.["id"]?)
    end

    def has?(headers : Hash(String, String)) : Bool
      headers.all? { |name, value| self.headers[name]? == value }
    end
  end

  # How the stub server answers a request.
  record Answer, status : Int32 = 200, headers : Hash(String, String) = JSON_HEADERS, body : String = ""

  alias Responder = Proc(Sent, Answer)

  class Route
    getter verb : String

    def initialize(@verb : String, @matcher : Proc(Sent, Bool)?, @answers : Array(Responder))
      @calls = 0
    end

    def matches?(sent : Sent) : Bool
      sent.verb == @verb && (@matcher.nil? || @matcher.not_nil!.call(sent))
    end

    def answer(sent : Sent) : Answer
      responder = @answers[{@calls, @answers.size - 1}.min]
      @calls += 1
      responder.call(sent)
    end
  end

  # The stand-in for WebMock: answers each request with the last route that
  # matches it, in turn through a route's answers, and records every request.
  class Stub
    getter url : String
    getter requests = [] of Sent

    def initialize(host : String = "127.0.0.1")
      @routes = [] of Route
      @server = ::HTTP::Server.new { |context| serve(context) }
      address = @server.bind_tcp("127.0.0.1", 0)
      @url = "http://#{host}:#{address.port}/mcp"
      spawn { @server.listen }
      Fiber.yield
    end

    def on(verb : String, matcher : Proc(Sent, Bool)? = nil, answers : Array(Responder) = [] of Responder) : Nil
      @routes << Route.new(verb, matcher, answers)
    end

    def on(verb : String, matcher : Proc(Sent, Bool)? = nil, &block : Sent -> Answer) : Nil
      on(verb, matcher, [block])
    end

    # The stand-in for upstream's stub_method.
    def stub_method(method : String, *, status : Int32 = 200, headers : Hash(String, String) = JSON_HEADERS,
                    body : String | Proc(Sent, String) | Nil = nil, result = nil, error = nil) : Nil
      reply = body || HTTPSpec.json_rpc(result: result, error: error)
      on("POST", ->(sent : Sent) { sent.rpc_method == method }) do |sent|
        text = reply.is_a?(String) ? reply : reply.call(sent)
        Answer.new(status, headers, text)
      end
    end

    def count(verb : String = "POST", headers : Hash(String, String) = {} of String => String) : Int32
      requests.count { |sent| sent.verb == verb && sent.has?(headers) }
    end

    def count(verb : String = "POST", headers : Hash(String, String) = {} of String => String, & : Sent -> Bool) : Int32
      requests.count { |sent| sent.verb == verb && sent.has?(headers) && yield sent }
    end

    def calls : Int32
      count { |sent| sent.rpc_method == "tools/call" }
    end

    def named(method : String) : Array(Sent)
      requests.select { |sent| sent.rpc_method == method }
    end

    # The session each request named *method* was sent in.
    def sessions(method : String) : Array(String?)
      named(method).map(&.headers["Mcp-Session-Id"]?)
    end

    def reset_requests : Nil
      @requests.clear
    end

    def close : Nil
      @server.close
    rescue IO::Error
      nil
    end

    private def serve(context : ::HTTP::Server::Context) : Nil
      request = context.request
      sent = Sent.new(request.method, request.headers, request.body.try(&.gets_to_end) || "")
      @requests << sent
      route = @routes.reverse.find(&.matches?(sent))
      answer = route ? route.answer(sent) : Answer.new(500, {"Content-Type" => "text/plain"}, "not stubbed")
      context.response.status_code = answer.status
      answer.headers.each { |name, value| context.response.headers[name] = value }
      context.response.print(answer.body)
    end
  end

  def self.json_rpc(*, result = nil, error = nil) : Proc(Sent, String)
    fields = {} of String => JSON::Any
    fields["result"] = any(result) unless result.nil?
    fields["error"] = any(error) unless error.nil?
    ->(sent : Sent) do
      message = {"jsonrpc" => JSON::Any.new("2.0"), "id" => sent.id || JSON::Any.new(nil)}
      message.merge(fields).to_json
    end
  end

  def self.discover_result
    {resultType: "complete", supportedVersions: ["2026-07-28"], capabilities: {tools: {} of String => String}}
  end

  def self.client(stub : Stub) : CrystalLLM::MCP::Client
    CrystalLLM::MCP::Client.new(MCPHTTP.new(stub.url, headers: {"Authorization" => "Bearer secret"}))
  end

  def self.with_stub(host : String = "127.0.0.1", & : Stub ->) : Nil
    stub = Stub.new(host)
    begin
      yield stub
    ensure
      stub.close
    end
  end

  def self.params(value) : Message
    hash(value)
  end

  def self.event(data : String = "", *, id : String? = nil, retry_after : Int32? = nil) : String
    fields = [] of String
    fields << "id: #{id}" if id
    fields << "retry: #{retry_after}" if retry_after
    fields << "data: #{data}"
    "#{fields.join("\n")}\n\n"
  end

  def self.answer(sent : Sent) : String
    {jsonrpc: "2.0", id: sent.id, result: {content: [] of String}}.to_json
  end

  def self.progress : String
    {jsonrpc: "2.0", method: "notifications/progress", params: {progress: 1}}.to_json
  end

  def self.cancelled_after(seconds : Float64 = 0.0) : Proc(Nil)
    started = Time.instant
    -> : Nil do
      raise CrystalLLM::CancelledError.new if (Time.instant - started).total_seconds > seconds
    end
  end

  def self.closed_port_url : String
    server = TCPServer.new("127.0.0.1", 0)
    port = server.local_address.port
    server.close
    "http://127.0.0.1:#{port}/mcp"
  end

  # A server for the real connection examples: answers connections in
  # order, one responder each, on raw sockets.
  def self.serve(responders : Array(Proc(TCPSocket, Message, Nil)), timeout : Float64 = 3.0, & : CrystalLLM::MCP::Client ->) : Nil
    server = TCPServer.new("127.0.0.1", 0)
    sockets = [] of TCPSocket
    spawn do
      responders.each do |respond|
        socket = server.accept? || break
        sockets << socket
        head = ""
        while (line = socket.gets(chomp: false)) && line != "\r\n"
          head += line
        end
        length = head[/^content-length: (\d+)/im, 1].to_i
        body = Bytes.new(length)
        socket.read_fully(body)
        respond.call(socket, JSON.parse(String.new(body)).as_h)
      end
    rescue IO::Error
      nil
    end
    address = "http://127.0.0.1:#{server.local_address.port}/mcp"
    transport = MCPHTTP.new(address, timeout: timeout, idempotent: ->(_name : String?) { true })
    yield CrystalLLM::MCP::Client.new(transport)
  ensure
    sockets.try &.each { |socket| socket.close rescue nil }
    server.try &.close
  end

  def self.discovered(socket : TCPSocket, request : Message) : Nil
    body = {jsonrpc: "2.0", id: request["id"], result: discover_result}.to_json
    socket << "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: #{body.bytesize}\r\n" \
              "Connection: close\r\n\r\n#{body}"
    socket.flush
    socket.close
  end

  def self.open_stream(socket : TCPSocket, *events : String, close : Bool = false) : Nil
    socket << "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nTransfer-Encoding: chunked\r\n" \
              "#{"Connection: close\r\n" if close}\r\n"
    events.each { |data| socket << "#{data.bytesize.to_s(16)}\r\n#{data}\r\n" }
    socket.flush
  end

  def self.raw_answer(request : Message) : String
    "data: #{{jsonrpc: "2.0", id: request["id"], result: {content: [] of String}}.to_json}\n\n"
  end
end

# Spec-only: the clock the deadline of a stream is measured with, which a
# spec moves ahead with `HTTPSpec.ahead`.
class CrystalLLM::MCP::HTTP::Stream
  private def now : Time::Instant
    if started = HTTPSpec.started
      started + HTTPSpec.ahead.seconds
    else
      previous_def
    end
  end
end

module HTTPSpec
  class_property started : Time::Instant? = nil
  class_property ahead = 0.0

  # Holds the clock of streams, at zero, for the block.
  def self.with_clock(&) : Nil
    self.started = Time.instant
    self.ahead = 0.0
    yield
  ensure
    self.started = nil
  end

  EVENTS_ENV = served_as("text/event-stream")
  JSON_ENV   = served_as("application/json")

  def self.served_as(type : String) : CrystalLLM::Transport::Env
    CrystalLLM::Transport::Env.new("post", URI.parse("http://127.0.0.1/mcp"),
      response_headers: ::HTTP::Headers{"content-type" => type})
  end

  # A stream of a request with *timeout*.
  def self.timed(timeout : Float64?, &on_message : Message ->) : MCPHTTP::Stream
    stream = MCPHTTP::Stream.new(JSON::Any.new("1"), on_message)
    request = CrystalLLM::Transport::Request.new("post")
    stream.attach(request, timeout, default: 10.0)
    stream
  end

  def self.timed(timeout : Float64?) : MCPHTTP::Stream
    timed(timeout) { nil }
  end

  def self.feed_at(stream : MCPHTTP::Stream, second : Number, chunk : String | Bytes,
                   env : CrystalLLM::Transport::Env? = nil) : Nil
    self.ahead = second.to_f64
    stream.feed(chunk.to_slice, env)
  end

  def self.data(payload) : String
    "data: #{payload.to_json}\n\n"
  end

  # Sends *events* on an open stream, six seconds before each.
  def self.write_slowly(socket : TCPSocket, events : Array(String), & : ->) : Nil
    socket << "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nTransfer-Encoding: chunked\r\n\r\n"
    events.each do |event|
      self.ahead += 6
      socket << "#{event.bytesize.to_s(16)}\r\n#{event}\r\n"
      socket.flush
      yield
    end
  rescue IO::Error
    nil
  end

  # Closes itself once it knows the server.
  LATE = "\xEF\xBB\xBF".to_slice
end

# A client that closes as soon as it has the server. It is defined among the
# clients, since `Client#listen`, which `support/mcp_internals.cr` reopens,
# looks its constants up from the class it runs on.
module CrystalLLM
  class MCP
    class ClosingClient < CrystalLLM::MCP::Client
      def server(options : CrystalLLM::MCP::HTTP::Options? = request_options) : CrystalLLM::MCP::Transport::Message
        result = super
        close
        result
      end
    end
  end
end

class QuietMCP < CrystalLLM::MCP
  url { ListenSpec.url }
  timeout 0.3
  after_change { |change| ListenSpec.changes.send(change) }
end

# On a busy machine a loopback connection now and then waits out its whole
# connect timeout though the server listens, most often the first one a
# process opens. Connecting once before an example, with a short timeout,
# takes that wait instead of the client under test.
module HTTPSpec
  def self.reach(url : String) : Nil
    port = URI.parse(url).port.not_nil!
    5.times do
      TCPSocket.new("127.0.0.1", port, connect_timeout: 0.5.seconds).close
      break
    rescue IO::TimeoutError
      nil
    end
  end

  def self.warm_up : Nil
    server = TCPServer.new("127.0.0.1", 0)
    reach("http://127.0.0.1:#{server.local_address.port}/mcp")
  ensure
    server.try(&.close)
  end
end

HTTPSpec.warm_up

# The MCPs of the listening examples, which reach the server ListenSpec
# names and report their changes to it.
module ListenSpec
  alias Seen = CrystalLLM::MCP::Change | Int32

  class_property url = ""
  class_property changes = Channel(Seen).new(100)

  def self.next_change : Seen
    select
    when change = changes.receive then change
    when timeout(5.seconds) then raise "no change arrived"
    end
  end

  def self.reset(url : String) : Nil
    HTTPSpec.reach(url)
    self.url = url
    self.changes = Channel(Seen).new(100)
  end
end

class ListeningMCP < CrystalLLM::MCP
  url { ListenSpec.url }
  after_change { |change| ListenSpec.changes.send(change) }
end

class SizingMCP < CrystalLLM::MCP
  url { ListenSpec.url }
  after_change { |change| ListenSpec.changes.send(change) }
  after_change { |change| ListenSpec.changes.send(tools.size) if change == "tools" }
end

describe CrystalLLM::MCP::HTTP do
  it "refuses plain HTTP outside loopback addresses" do
    expect_raises(ArgumentError, /HTTPS/) { CrystalLLM::MCP::HTTP.new("http://mcp.example.com/mcp") }
    CrystalLLM::MCP::HTTP.new("http://localhost:3000/mcp")
  end

  # Upstream reads the CA file off the Faraday connection. Here a server on
  # 127.0.0.1 presents a certificate only that CA file vouches for.
  it "connects with the TLS options of the configuration it is given" do
    dir = File.tempname("crystal_llm_mcp_tls")
    Dir.mkdir_p(dir)
    key = File.join(dir, "key.pem")
    cert = File.join(dir, "cert.pem")
    status = Process.run("openssl", ["req", "-x509", "-newkey", "rsa:2048", "-nodes", "-keyout", key, "-out", cert,
                                     "-days", "1", "-subj", "/CN=127.0.0.1", "-addext", "subjectAltName=IP:127.0.0.1"])
    status.success?.should be_true
    context = OpenSSL::SSL::Context::Server.new
    context.certificate_chain = cert
    context.private_key = key
    server = ::HTTP::Server.new do |http|
      body = JSON.parse(http.request.body.not_nil!.gets_to_end)
      http.response.content_type = "application/json"
      http.response.print({jsonrpc: "2.0", id: body["id"], result: HTTPSpec.discover_result}.to_json)
    end
    address = server.bind_tls("127.0.0.1", 0, context)
    spawn { server.listen }
    url = "https://127.0.0.1:#{address.port}/mcp"

    tls = CrystalLLM.context { |config| config.ssl = {ca_file: cert} }
    http = CrystalLLM::MCP::HTTP.new(url, config: tls.config)
    CrystalLLM::MCP::Client.new(http).server["supportedVersions"].should eq(HTTPSpec.any(["2026-07-28"]))

    expect_raises(CrystalLLM::ConnectionError) do
      CrystalLLM::MCP::Client.new(CrystalLLM::MCP::HTTP.new(url)).server
    end
  ensure
    server.try(&.close)
    dir.try { |path| FileUtils.rm_rf(path) }
  end

  it "names the opt-in when it refuses plain HTTP" do
    expect_raises(ArgumentError, /allow_http: true/) { CrystalLLM::MCP::HTTP.new("http://tools:4011/mcp") }
  end

  describe "with allow_http" do
    # 0.0.0.0 is no loopback name, but reaches the stub server on this
    # machine, as a Compose service would on its network.
    it "talks to a server over plain HTTP" do
      HTTPSpec.with_stub("0.0.0.0") do |stub|
        stub.stub_method("server/discover", result: HTTPSpec.discover_result)
        stub.stub_method("tools/list", result: {tools: [] of String})
        expect_raises(ArgumentError, /allow_http: true/) { CrystalLLM::MCP::HTTP.new(stub.url) }
        client = CrystalLLM::MCP::Client.new(CrystalLLM::MCP::HTTP.new(stub.url, allow_http: true))

        client.list("tools/list", "tools").should eq([] of JSON::Any)
      end
    end

    it "still refuses URLs that carry credentials" do
      expect_raises(ArgumentError, /credentials/) do
        CrystalLLM::MCP::HTTP.new("http://user:hunter2@tools:4011/mcp", allow_http: true)
      end
    end

    it "still refuses other schemes" do
      expect_raises(ArgumentError, /HTTPS/) { CrystalLLM::MCP::HTTP.new("ftp://tools/mcp", allow_http: true) }
    end
  end

  it "keeps the password out of the refusal" do
    error = expect_raises(ArgumentError) { CrystalLLM::MCP::HTTP.new("https://user:hunter2@mcp.example.com/mcp") }
    error.message.to_s.should_not contain("hunter2")
  end

  describe "with a malformed URL" do
    malformed = "https://user:hunter2@bad host/mcp"

    expect_no_url = ->(block : Proc(Nil)) do
      error = expect_raises(ArgumentError, "The MCP server URL is malformed") { block.call }
      error.inspect_with_backtrace.should_not contain("hunter2")
      error.cause.should be_nil
    end

    it "keeps it out of the refusal" do
      expect_no_url.call(-> { CrystalLLM::MCP::HTTP.new(malformed); nil })
    end

    it "keeps it out of the name of an inline MCP" do
      expect_no_url.call(-> { CrystalLLM.mcp(url: malformed).name; nil })
    end

    it "keeps it out of an OAuth refusal" do
      mcp = CrystalLLM.mcp(url: malformed, oauth: true)

      expect_no_url.call(-> { mcp.authorization_url(redirect_uri: "https://app.example.com/callback"); nil })
    end
  end

  it "refuses URLs that carry credentials" do
    expect_raises(ArgumentError, /credentials/) { CrystalLLM::MCP::HTTP.new("https://mcp.example.com@attacker.io/mcp") }
  end

  it "sends the MCP headers with each request" do
    HTTPSpec.with_stub do |stub|
      stub.stub_method("server/discover", result: HTTPSpec.discover_result)
      stub.stub_method("tools/call", result: {content: [] of String})

      HTTPSpec.client(stub).request("tools/call", HTTPSpec.params({name: "search", arguments: {} of String => String}))

      stub.count(headers: {"Mcp-Protocol-Version" => "2026-07-28", "Mcp-Method" => "tools/call",
                           "Mcp-Name" => "search", "Authorization" => "Bearer secret"}).should be > 0
    end
  end

  it "names the task in the Mcp-Name header of task requests" do
    HTTPSpec.with_stub do |stub|
      stub.stub_method("server/discover", result: HTTPSpec.discover_result)
      stub.stub_method("tasks/get", result: {resultType: "complete", taskId: "task-1", status: "working"})

      HTTPSpec.client(stub).request("tasks/get", HTTPSpec.params({taskId: "task-1"}))

      stub.count(headers: {"Mcp-Method" => "tasks/get", "Mcp-Name" => "task-1"}).should be > 0
    end
  end

  it "sends mirrored tool arguments as Mcp-Param headers" do
    HTTPSpec.with_stub do |stub|
      stub.stub_method("server/discover", result: HTTPSpec.discover_result)
      stub.stub_method("tools/call", result: {content: [] of String})

      HTTPSpec.client(stub).request("tools/call", HTTPSpec.params({name: "query", arguments: {} of String => String}),
        headers: {"Region" => " us-west1"})

      stub.count(headers: {"Mcp-Param-Region" => HTTPSpec.base64(" us-west1")}).should be > 0
    end
  end

  it "encodes header values that are not plain ASCII" do
    HTTPSpec.with_stub do |stub|
      stub.stub_method("server/discover", result: HTTPSpec.discover_result)
      stub.stub_method("resources/read", result: {contents: [] of String})

      HTTPSpec.client(stub).request("resources/read", HTTPSpec.params({uri: "file:///Überblick.md"}))

      stub.count(headers: {"Mcp-Name" => HTTPSpec.base64("file:///Überblick.md")}).should be > 0
    end
  end

  describe "nested mirrored parameters through MCP" do
    definition = {name: "query", inputSchema: {type: "object", properties: {
      routing: {type: "object", properties: {region: {:type => "string", "x-mcp-header" => "Region"}}},
    }}}

    with_query = ->(definitions : JSON::Any, block : Proc(HTTPSpec::Stub, CrystalLLM::MCP, Nil)) do
      HTTPSpec.with_stub do |stub|
        stub.stub_method("server/discover", result: HTTPSpec.discover_result)
        stub.stub_method("tools/list", result: {resultType: "complete", tools: definitions, ttlMs: 0, cacheScope: "public"})
        stub.stub_method("tools/call", result: {content: [{type: "text", text: "ok"}]})
        mcp = CrystalLLM.mcp(url: stub.url, name: "query")
        begin
          block.call(stub, mcp)
        ensure
          mcp.close
        end
      end
    end

    it "sends the nested argument header without changing the request body" do
      with_query.call(HTTPSpec.any([definition]), ->(stub : HTTPSpec::Stub, mcp : CrystalLLM::MCP) do
        mcp.call(:query, routing: {"region" => "us-west1"}).text.should eq("ok")

        headers = {"Mcp-Method" => "tools/call", "Mcp-Param-Region" => "us-west1"}
        stub.count(headers: headers) { |sent|
          sent.json.try(&.dig?("params", "arguments")) == HTTPSpec.any({routing: {region: "us-west1"}})
        }.should eq(1)
        nil
      end)
    end

    ["Hello, 世界", " padded ", "line1\nline2", "=?base64?literal?="].each do |value|
      it "encodes the nested value #{value.inspect} with the existing HTTP sentinel" do
        with_query.call(HTTPSpec.any([definition]), ->(stub : HTTPSpec::Stub, mcp : CrystalLLM::MCP) do
          mcp.call(:query, routing: {region: value})

          stub.count(headers: {"Mcp-Param-Region" => HTTPSpec.base64(value)}).should eq(1)
          nil
        end)
      end
    end

    it "mirrors fixed nested arguments when a shaped tool is called" do
      with_query.call(HTTPSpec.any([definition]), ->(stub : HTTPSpec::Stub, _mcp : CrystalLLM::MCP) do
        mcp_class = CrystalLLM::MCP.define(url: stub.url, name: "query")
        options = CrystalLLM::MCP::ToolOptions.new
        options.fixed_arguments = CrystalLLM::MCP.fixed_argument_settings({routing: {region: "us-west1"}})
        mcp_class.named_tools << {"query", options}
        shaped = mcp_class.new
        begin
          shaped.tools.first.call({} of String => JSON::Any).as(CrystalLLM::MCP::Result).text.should eq("ok")
          stub.count(headers: {"Mcp-Param-Region" => "us-west1"}).should eq(1)
        ensure
          shaped.close
        end
        nil
      end)
    end

    describe "with an invalid nested declaration" do
      it "excludes the invalid tool, logs its name, and leaves a valid tool callable" do
        invalid = HTTPSpec.any(definition).as_h
        invalid = JSON.parse(invalid.to_json.sub(%("query"), %("invalid_query")).sub(%("Region"), %("Bad Name")))
        definitions = HTTPSpec.any([HTTPSpec.any(definition), invalid])

        with_query.call(definitions, ->(_stub : HTTPSpec::Stub, mcp : CrystalLLM::MCP) do
          log = capture_log do
            mcp.tools.map(&.as(CrystalLLM::MCP::Tool).server_name).should eq(["query"])
          end
          log.should contain("invalid_query")
          log.should contain("invalid x-mcp-header")
          mcp.call(:query, routing: {region: "us-west1"}).text.should eq("ok")
          nil
        end)
      end
    end

    describe "with an annotation reached through an array" do
      it "excludes the tool from the list offered to the model" do
        definitions = HTTPSpec.any([{name: "invalid_query", inputSchema: {type: "object", properties: {
          routes: {type: "array", items: definition[:inputSchema][:properties][:routing]},
        }}}])

        with_query.call(definitions, ->(_stub : HTTPSpec::Stub, mcp : CrystalLLM::MCP) do
          mcp.tools.should be_empty
          nil
        end)
      end
    end
  end

  it "reads responses sent as an event stream and yields their notifications" do
    HTTPSpec.with_stub do |stub|
      stub.stub_method("server/discover", result: HTTPSpec.discover_result)
      stub.stub_method("tools/call", headers: HTTPSpec::EVENTS, body: ->(sent : HTTPSpec::Sent) do
        progress = {jsonrpc: "2.0", method: "notifications/progress", params: {progress: 1, total: 2}}
        result = {jsonrpc: "2.0", id: sent.id, result: {content: [{type: "text", text: "done"}]}}
        "event: message\ndata: #{progress.to_json}\n\nevent: message\ndata: #{result.to_json}\n\n"
      end)
      notifications = [] of HTTPSpec::Message

      result = HTTPSpec.client(stub).request("tools/call", HTTPSpec.params({name: "slow", arguments: {} of String => String})) do |message|
        notifications << message
      end

      result.should eq(HTTPSpec.hash({content: [{type: "text", text: "done"}]}))
      notifications.map(&.["method"].as_s).should eq(["notifications/progress"])
    end
  end

  it "leaves OAuth state alone when the server reports an unrelated failure" do
    HTTPSpec.with_stub do |stub|
      challenges = [] of CrystalLLM::MCP::OAuth::Challenge
      on_challenge = ->(challenge : CrystalLLM::MCP::OAuth::Challenge) { challenges << challenge; nil }
      http = CrystalLLM::MCP::HTTP.new(stub.url, on_challenge: on_challenge)
      stub.on("POST") { HTTPSpec::Answer.new(400, {"WWW-Authenticate" => %(Bearer realm="other")}) }

      expect_raises(CrystalLLM::MCP::Error) do
        http.request(HTTPSpec.hash({id: 1, method: "tools/list"}), version: "2026-07-28") { nil }
      end
      challenges.should be_empty
    end
  end

  it "replaces invalid bytes in a JSON body" do
    HTTPSpec.with_stub do |stub|
      stub.stub_method("server/discover", result: HTTPSpec.discover_result)
      stub.stub_method("tools/call", body: ->(sent : HTTPSpec::Sent) do
        %({"jsonrpc":"2.0","id":#{sent.id.to_json},"result":{"text":"caf\xE9 €"}})
      end)

      HTTPSpec.client(stub).request("tools/call", HTTPSpec.params({name: "search"}))
        .should eq(HTTPSpec.hash({text: "caf\uFFFD €"}))
    end
  end

  it "replaces invalid bytes in an event" do
    HTTPSpec.with_stub do |stub|
      stub.stub_method("server/discover", result: HTTPSpec.discover_result)
      stub.stub_method("tools/call", headers: HTTPSpec::EVENTS, body: ->(sent : HTTPSpec::Sent) do
        %(data: {"jsonrpc":"2.0","id":#{sent.id.to_json},"result":{"text":"caf\xE9 €"}}\n\n)
      end)

      HTTPSpec.client(stub).request("tools/call", HTTPSpec.params({name: "search"}))
        .should eq(HTTPSpec.hash({text: "caf\uFFFD €"}))
    end
  end

  it "goes on with a call when the server refuses the answer to its own request" do
    HTTPSpec.with_stub do |stub|
      stub.stub_method("server/discover", result: HTTPSpec.discover_result)
      stub.on("POST", ->(sent : HTTPSpec::Sent) { sent.id == JSON::Any.new("roots-1") }) { HTTPSpec::Answer.new(401) }
      stub.stub_method("tools/call", headers: HTTPSpec::EVENTS, body: ->(sent : HTTPSpec::Sent) do
        ask = {jsonrpc: "2.0", id: "roots-1", method: "roots/list"}
        result = {jsonrpc: "2.0", id: sent.id, result: {content: [] of String}}
        "data: #{ask.to_json}\n\ndata: #{result.to_json}\n\n"
      end)

      HTTPSpec.client(stub).request("tools/call", HTTPSpec.params({name: "deploy"})).should eq(HTTPSpec.hash({content: [] of String}))
    end
  end

  it "falls back to the initialize handshake when the server does not know server/discover" do
    HTTPSpec.with_stub do |stub|
      stub.stub_method("server/discover", status: 400, body: "Bad Request: missing session")
      stub.stub_method("initialize", headers: {"Content-Type" => "application/json", "Mcp-Session-Id" => "session-1"},
        result: {protocolVersion: "2025-06-18", capabilities: {} of String => String})
      stub.stub_method("notifications/initialized", status: 202, body: "")
      stub.stub_method("tools/list", result: {tools: [] of String})
      client = HTTPSpec.client(stub)

      client.request("tools/list")

      client.version.should eq("2025-06-18")
      stub.count(headers: {"Mcp-Session-Id" => "session-1", "Mcp-Protocol-Version" => "2025-06-18"}).should eq(2)
    end
  end

  it "does not fall back when a modern server rejects the protocol version" do
    HTTPSpec.with_stub do |stub|
      stub.stub_method("server/discover", status: 400, error: {
        code: -32_022, message: "Unsupported protocol version", data: {supported: ["2027-01-01"]},
      })

      expect_raises(CrystalLLM::MCP::Error, "Unsupported protocol version") { HTTPSpec.client(stub).server }
      stub.count(&.body.includes?("initialize")).should eq(0)
    end
  end

  it "raises the scopes and reason of a server's insufficient scope challenge" do
    HTTPSpec.with_stub do |stub|
      stub.stub_method("server/discover", result: HTTPSpec.discover_result)
      stub.stub_method("tools/call", status: 403, body: "", headers: {
        "WWW-Authenticate" => %(Bearer error="insufficient_scope", scope="repo read:org", ) +
                              %(error_description="Additional scopes required: repo"),
      })

      error = expect_raises(CrystalLLM::MCP::InsufficientScopeError) do
        HTTPSpec.client(stub).request("tools/call", HTTPSpec.params({name: "list_issues"}))
      end
      [error.message, error.provider_message, error.error_code, error.scopes]
        .should eq(["127.0.0.1 refused the request: Additional scopes required: repo",
                    "Additional scopes required: repo", "insufficient_scope", %w[repo read:org]])
      error.should be_a(CrystalLLM::ForbiddenError)
    end
  end

  it "finds the scope challenge among challenges for other schemes" do
    HTTPSpec.with_stub do |stub|
      stub.stub_method("server/discover", result: HTTPSpec.discover_result)
      stub.stub_method("tools/call", status: 403, body: "", headers: {
        "WWW-Authenticate" => %(DPoP error="invalid_token", Bearer error="insufficient_scope", scope="repo"),
      })

      error = expect_raises(CrystalLLM::MCP::InsufficientScopeError) do
        HTTPSpec.client(stub).request("tools/call", HTTPSpec.params({name: "list_issues"}))
      end
      error.scopes.should eq(["repo"])
    end
  end

  it "raises a plain forbidden error for a 403 without a scope challenge" do
    HTTPSpec.with_stub do |stub|
      stub.stub_method("server/discover", result: HTTPSpec.discover_result)
      stub.stub_method("tools/call", status: 403, body: "",
        headers: {"WWW-Authenticate" => %(Bearer error="invalid_token")})

      error = expect_raises(CrystalLLM::ForbiddenError, "127.0.0.1 refused the request: invalid_token") do
        HTTPSpec.client(stub).request("tools/call", HTTPSpec.params({name: "list_issues"}))
      end
      error.should_not be_a(CrystalLLM::MCP::InsufficientScopeError)
    end
  end

  describe "cancellation" do
    with_cancellable = ->(block : Proc(HTTPSpec::Stub, Nil)) do
      HTTPSpec.with_stub do |stub|
        stub.stub_method("tools/call", headers: HTTPSpec::EVENTS, body: "event: message\ndata: {}\n\n")
        stub.stub_method("notifications/cancelled", status: 202, body: "")
        block.call(stub)
      end
    end
    # Raises once the server has the call, as a chat cancelled meanwhile does.
    once_called = ->(stub : HTTPSpec::Stub) do
      -> : Nil { raise CrystalLLM::CancelledError.new if stub.calls > 0 }
    end
    cancelled_body = ->(sent : HTTPSpec::Sent) { sent.body.includes?("notifications/cancelled") }

    it "closes the stream of a 2026-07-28 request" do
      with_cancellable.call(->(stub : HTTPSpec::Stub) do
        stub.stub_method("server/discover", result: HTTPSpec.discover_result)
        client = HTTPSpec.client(stub)

        expect_raises(CrystalLLM::CancelledError) do
          CrystalLLM::Support::Cancellation.watch(once_called.call(stub)) do
            client.request("tools/call", HTTPSpec.params({name: "slow"}))
          end
        end
        stub.count(&cancelled_body).should eq(0)
        nil
      end)
    end

    it "tells an older server that the request is cancelled" do
      with_cancellable.call(->(stub : HTTPSpec::Stub) do
        stub.stub_method("server/discover", status: 404, body: "")
        stub.stub_method("initialize", result: {protocolVersion: "2025-06-18", capabilities: {} of String => String})
        stub.stub_method("notifications/initialized", status: 202, body: "")
        client = HTTPSpec.client(stub)

        client.server
        expect_raises(CrystalLLM::CancelledError) do
          CrystalLLM::Support::Cancellation.watch(once_called.call(stub)) do
            client.request("tools/call", HTTPSpec.params({name: "slow"}))
          end
        end
        stub.count(&cancelled_body).should be > 0
        nil
      end)
    end

    it "reuses the client after a stream is cancelled without retrying the cancelled call" do
      with_cancellable.call(->(stub : HTTPSpec::Stub) do
        stub.stub_method("server/discover", result: HTTPSpec.discover_result)
        client = HTTPSpec.client(stub)
        client.server

        expect_raises(CrystalLLM::CancelledError) do
          CrystalLLM::Support::Cancellation.watch(once_called.call(stub)) do
            client.request("tools/call", HTTPSpec.params({name: "slow"}))
          end
        end
        stub.stub_method("tools/call", result: {content: [{type: "text", text: "ready"}]})

        client.request("tools/call", HTTPSpec.params({name: "echo"})).dig("content", 0, "text").should eq("ready")
        stub.calls.should eq(2)
        client.close
        nil
      end)
    end
  end

  describe "sessions of older servers" do
    with_sessions = ->(block : Proc(HTTPSpec::Stub, Array(String), Nil)) do
      HTTPSpec.with_stub do |stub|
        ended = [] of String
        sessions = 0
        stub.on("POST") do |sent|
          body = sent.json.not_nil!
          case sent.rpc_method
          when "server/discover" then HTTPSpec::Answer.new(404)
          when "initialize"
            sessions += 1
            HTTPSpec::Answer.new(200, {"Content-Type" => "application/json", "Mcp-Session-Id" => "session-#{sessions}"},
              HTTPSpec.json_rpc(result: {protocolVersion: "2025-06-18", capabilities: {} of String => String}).call(sent))
          else
            if !body.has_key?("id")
              HTTPSpec::Answer.new(202)
            elsif ended.includes?(sent.headers["Mcp-Session-Id"]?)
              HTTPSpec::Answer.new(404)
            else
              HTTPSpec::Answer.new(body: HTTPSpec.json_rpc(result: {tools: [] of String}).call(sent))
            end
          end
        end
        block.call(stub, ended)
      end
    end

    initializations = ->(stub : HTTPSpec::Stub) do
      stub.count { |sent| sent.rpc_method == "initialize" && !sent.headers.has_key?("Mcp-Session-Id") }
    end

    # An answer that runs *block* first.
    answering = ->(block : Proc(HTTPSpec::Sent, Nil)) do
      HTTPSpec::Responder.new do |sent|
        block.call(sent)
        HTTPSpec::Answer.new(body: HTTPSpec.json_rpc(result: {} of String => String).call(sent))
      end
    end
    named = ->(method : String) { ->(sent : HTTPSpec::Sent) { sent.rpc_method == method } }
    empty_stream = HTTPSpec::Answer.new(200, HTTPSpec::EVENTS)
    filter = ->(uris : Array(String)) { HTTPSpec.hash({resourceSubscriptions: uris}) }

    it "binds notifications to a session only after a complete handshake" do
      with_sessions.call(->(stub : HTTPSpec::Stub, _ended : Array(String)) do
        http = CrystalLLM::MCP::HTTP.new(stub.url)
        notification = HTTPSpec.hash({method: "notifications/initialized"})
        http.notify(notification, version: "2025-06-18")
        attempts = 0
        stub.on("POST", ->(sent : HTTPSpec::Sent) { sent.rpc_method == "initialize" && (attempts += 1) == 1 }) do
          HTTPSpec::Answer.new(202)
        end
        expect_raises(CrystalLLM::MCP::Error, /did not answer/) do
          http.request(HTTPSpec.hash({id: 1, method: "initialize"}), version: nil) { nil }
        end
        http.session.should be_nil
        http.session_key.should be_nil
        http.session_server.should be_nil
        http.request(HTTPSpec.hash({id: 2, method: "initialize"}), version: nil) { nil }
        http.notify(notification, version: "2025-06-18")

        stub.count(headers: {"Mcp-Session-Id" => "session-1"}).should eq(1)
        nil
      end)
    end

    it "ends a session on close while an RPC still has a reference to it" do
      with_sessions.call(->(stub : HTTPSpec::Stub, _ended : Array(String)) do
        client = HTTPSpec.client(stub)
        stub.on("DELETE") { HTTPSpec::Answer.new(204) }
        deleted = [] of Int32
        stub.on("POST", named.call("tools/call"), [answering.call(->(_sent : HTTPSpec::Sent) do
          client.close
          deleted << stub.count("DELETE", headers: {"Mcp-Session-Id" => "session-1"})
          nil
        end)])
        client.request("tools/call")

        deleted.should eq([1])
        stub.count("DELETE").should eq(1)
        nil
      end)
    end

    it "releases an allocation after a handshake returns an unsupported revision" do
      with_sessions.call(->(stub : HTTPSpec::Stub, _ended : Array(String)) do
        stub.stub_method("initialize", result: {protocolVersion: "2021-01-01"},
          headers: {"Content-Type" => "application/json", "Mcp-Session-Id" => "allocated"})
        stub.on("DELETE") { HTTPSpec::Answer.new(204) }

        expect_raises(CrystalLLM::MCP::Error, /does not speak/) { HTTPSpec.client(stub).server }
        stub.count("DELETE", headers: {"Mcp-Session-Id" => "allocated"}).should eq(1)
        stub.count(headers: {"Mcp-Session-Id" => "allocated"}).should eq(0)
        nil
      end)
    end

    it "releases the new session if the server refuses the initialized notification" do
      with_sessions.call(->(stub : HTTPSpec::Stub, _ended : Array(String)) do
        client = HTTPSpec.client(stub)
        refusals = 0
        stub.on("POST", ->(sent : HTTPSpec::Sent) do
          sent.rpc_method == "notifications/initialized" && (refusals += 1) == 1
        end) { HTTPSpec::Answer.new(503) }
        stub.on("DELETE") { HTTPSpec::Answer.new(204) }
        ended_first = {"Mcp-Session-Id" => "session-1", "MCP-Protocol-Version" => "2025-06-18"}

        expect_raises(CrystalLLM::MCP::Error, /503/) { client.server }
        stub.count("DELETE", headers: ended_first).should eq(1)
        client.version.should be_nil

        client.request("tools/list").should eq(HTTPSpec.hash({tools: [] of String}))
        initializations.call(stub).should eq(2)
        stub.count("DELETE").should eq(1)
        nil
      end)
    end

    it "closes a legacy client between discovery and the first subscription request" do
      with_sessions.call(->(stub : HTTPSpec::Stub, _ended : Array(String)) do
        listening = CrystalLLM::MCP::ClosingClient.new(CrystalLLM::MCP::HTTP.new(stub.url))
        stub.on("DELETE") { HTTPSpec::Answer.new(204) }

        expect_raises(CrystalLLM::MCP::SessionExpired) { listening.listen({} of String => JSON::Any) { nil } }
        stub.named("ping").should be_empty
        stub.count("GET").should eq(0)
        initializations.call(stub).should eq(1)
        nil
      end)
    end

    describe "without a server-issued session ID" do
      without_ids = ->(block : Proc(HTTPSpec::Stub, Nil)) do
        with_sessions.call(->(stub : HTTPSpec::Stub, _ended : Array(String)) do
          stub.stub_method("initialize", result: {protocolVersion: "2025-11-25"})
          block.call(stub)
        end)
      end

      it "leaves no handshake behind when initialized fails without a session ID" do
        without_ids.call(->(stub : HTTPSpec::Stub) do
          http = CrystalLLM::MCP::HTTP.new(stub.url)
          stub.stub_method("notifications/initialized", status: 503, body: "")

          expect_raises(CrystalLLM::MCP::Error, /503/) { CrystalLLM::MCP::Client.new(http).server }
          http.session_key.should be_nil
          stub.count("DELETE").should eq(0)
          nil
        end)
      end

      it "rejects an unsupported revision without attempting to delete a session" do
        without_ids.call(->(stub : HTTPSpec::Stub) do
          stub.stub_method("initialize", result: {protocolVersion: "2021-01-01"})
          expect_raises(CrystalLLM::MCP::Error, /does not speak/) { HTTPSpec.client(stub).server }
          stub.count("DELETE").should eq(0)
          nil
        end)
      end

      it "uses the current handshake when opening a legacy stream directly" do
        without_ids.call(->(stub : HTTPSpec::Stub) do
          http = CrystalLLM::MCP::HTTP.new(stub.url)
          http.request(HTTPSpec.hash({id: 1, method: "initialize"}), version: nil) { nil }
          stub.on("GET") { empty_stream }

          http.listen(nil, version: "2025-11-25") { nil }.should be_nil
          stub.count("GET") { |sent| !sent.headers.has_key?("Mcp-Session-Id") }.should eq(1)
          nil
        end)
      end

      it "does not open a stream after the caller closed the client during acknowledgment" do
        without_ids.call(->(stub : HTTPSpec::Stub) do
          client = HTTPSpec.client(stub)
          stub.on("GET") { empty_stream }

          expect_raises(CrystalLLM::MCP::SessionExpired) do
            client.listen(filter.call(["file:///a"])) { client.close }
          end
          stub.count("GET").should eq(0)
          stub.count("DELETE").should eq(0)
          initializations.call(stub).should eq(1)
          nil
        end)
      end

      it "retries setup on the replacement session even though both IDs are nil" do
        without_ids.call(->(stub : HTTPSpec::Stub) do
          client = HTTPSpec.client(stub)
          attempts = 0
          stub.on("POST", named.call("resources/subscribe"), [answering.call(->(_sent : HTTPSpec::Sent) do
            attempts += 1
            if attempts == 1
              client.close
              client.server
            end
            nil
          end)])
          stub.on("GET") { empty_stream }
          heard = [] of String
          client.listen(filter.call(["file:///a"])) { |event| heard << event["method"].as_s; nil }

          heard.should eq([CrystalLLM::MCP::Client::ACKNOWLEDGED])
          attempts.should eq(2)
          initializations.call(stub).should eq(2)
          nil
        end)
      end

      it "discards late events even if the client already reconnected without an ID" do
        without_ids.call(->(stub : HTTPSpec::Stub) do
          client = HTTPSpec.client(stub)
          stub.on("GET") do
            client.close
            client.server
            event = {jsonrpc: "2.0", method: "notifications/resources/updated", params: {uri: "file:///a"}}
            HTTPSpec::Answer.new(200, HTTPSpec::EVENTS, HTTPSpec.data(event))
          end
          heard = [] of String
          client.listen(filter.call(["file:///a"])) { |event| heard << event["method"].as_s; nil }

          heard.should eq([CrystalLLM::MCP::Client::ACKNOWLEDGED])
          stub.count("GET") { |sent| !sent.headers.has_key?("Mcp-Session-Id") }.should eq(1)
          stub.count("DELETE").should eq(0)
          initializations.call(stub).should eq(2)
          nil
        end)
      end
    end

    it "subscribes again if a parallel handshake completes during setup" do
      with_sessions.call(->(stub : HTTPSpec::Stub, ended : Array(String)) do
        client = HTTPSpec.client(stub)
        stub.on("POST", named.call("resources/subscribe"), [answering.call(->(_sent : HTTPSpec::Sent) do
          if stub.named("resources/subscribe").size == 1
            ended << "session-1"
            client.request("tools/list")
          end
          nil
        end)])
        stub.on("GET", ->(sent : HTTPSpec::Sent) { sent.has?({"Mcp-Session-Id" => "session-2"}) }) { empty_stream }
        2.times { client.listen(filter.call(["file:///a"])) { nil } }

        stub.sessions("resources/subscribe").should eq(%w[session-1 session-2 session-2])
        initializations.call(stub).should eq(2)
        nil
      end)
    end

    it "repeats every resource subscription when the session expires partway through setup" do
      with_sessions.call(->(stub : HTTPSpec::Stub, _ended : Array(String)) do
        client = HTTPSpec.client(stub)
        stub.on("POST", named.call("resources/subscribe")) do |sent|
          next HTTPSpec::Answer.new(404) if stub.named("resources/subscribe").size == 2

          HTTPSpec::Answer.new(body: HTTPSpec.json_rpc(result: {} of String => String).call(sent))
        end
        stub.on("GET", ->(sent : HTTPSpec::Sent) { sent.has?({"Mcp-Session-Id" => "session-2"}) }) { empty_stream }
        acknowledgments = [] of String
        client.listen(filter.call(%w[file:///a file:///b])) { |event| acknowledgments << event["method"].as_s; nil }

        acknowledgments.should eq([CrystalLLM::MCP::Client::ACKNOWLEDGED])
        sent = stub.named("resources/subscribe").map do |request|
          {request.headers["Mcp-Session-Id"]?, request.json.not_nil!["params"]["uri"].as_s}
        end
        sent.should eq([{"session-1", "file:///a"}, {"session-1", "file:///b"},
                        {"session-2", "file:///a"}, {"session-2", "file:///b"}])
        nil
      end)
    end

    it "retries a broken subscription setup only once" do
      with_sessions.call(->(stub : HTTPSpec::Stub, ended : Array(String)) do
        ended.push("session-1", "session-2")
        stub.on("GET") { empty_stream }

        expect_raises(CrystalLLM::MCP::SessionExpired) do
          HTTPSpec.client(stub).listen({} of String => JSON::Any) { nil }
        end
        stub.count("GET").should eq(0)
        nil
      end)
    end

    it "keeps a successful handshake whose session header arrives on an HTTP error" do
      with_sessions.call(->(stub : HTTPSpec::Stub, _ended : Array(String)) do
        stub.stub_method("initialize", status: 400, result: {protocolVersion: "2025-11-25"},
          headers: {"Content-Type" => "application/json", "Mcp-Session-Id" => "late"})

        HTTPSpec.client(stub).request("tools/list")

        stub.count(headers: {"Mcp-Session-Id" => "late"}).should eq(2)
        nil
      end)
    end

    it "starts a new session when the server ends the old one" do
      with_sessions.call(->(stub : HTTPSpec::Stub, ended : Array(String)) do
        client = HTTPSpec.client(stub)
        client.request("tools/list")
        ended << "session-1"

        client.request("tools/list").should eq(HTTPSpec.hash({tools: [] of String}))
        initializations.call(stub).should eq(2)
        stub.count(headers: {"Mcp-Session-Id" => "session-2"}).should eq(2)
        nil
      end)
    end

    it "gives up when the new session ends too" do
      with_sessions.call(->(stub : HTTPSpec::Stub, ended : Array(String)) do
        client = HTTPSpec.client(stub)
        client.request("tools/list")
        ended.push("session-1", "session-2")

        expect_raises(CrystalLLM::MCP::Error, "127.0.0.1 ended the session") { client.request("tools/list") }
        initializations.call(stub).should eq(2)
        nil
      end)
    end

    it "keeps the session a request started while another request waited on the old one" do
      with_sessions.call(->(stub : HTTPSpec::Stub, ended : Array(String)) do
        client = HTTPSpec.client(stub)
        client.request("tools/list")
        recovered_meanwhile = HTTPSpec::Responder.new do |_sent|
          ended << "session-1"
          client.request("tools/list")
          HTTPSpec::Answer.new(404)
        end
        answered = HTTPSpec::Responder.new do |sent|
          HTTPSpec::Answer.new(body: HTTPSpec.json_rpc(result: {content: [] of String}).call(sent))
        end
        stub.on("POST", ->(sent : HTTPSpec::Sent) { sent.rpc_method == "tools/call" }, [recovered_meanwhile, answered])

        client.request("tools/call").should eq(HTTPSpec.hash({content: [] of String}))
        initializations.call(stub).should eq(2)
        nil
      end)
    end

    it "keeps the session a request started while the session stream waited on the old one" do
      with_sessions.call(->(stub : HTTPSpec::Stub, ended : Array(String)) do
        client = HTTPSpec.client(stub)
        client.request("tools/list")
        stub.on("GET") do
          ended << "session-1"
          client.request("tools/list")
          HTTPSpec::Answer.new(404)
        end

        expect_raises(CrystalLLM::MCP::SessionExpired) { client.listen({} of String => JSON::Any) { nil } }
        initializations.call(stub).should eq(2)
        stub.count("GET", headers: {"Mcp-Session-Id" => "session-1"}).should eq(1)
        nil
      end)
    end

    it "gives callable headers the HTTP method of each request" do
      with_sessions.call(->(stub : HTTPSpec::Stub, _ended : Array(String)) do
        verbs = [] of String
        headers = ->(verb : String) do
          verbs << verb
          {} of String => String
        end
        client = CrystalLLM::MCP::Client.new(CrystalLLM::MCP::HTTP.new(stub.url, headers: headers))
        stub.on("GET") { HTTPSpec::Answer.new(405) }
        stub.on("DELETE") { HTTPSpec::Answer.new(204) }

        client.request("tools/list")
        expect_raises(CrystalLLM::MCP::Error, "127.0.0.1 sends no events") do
          client.listen({} of String => JSON::Any) { nil }
        end
        client.close

        verbs.uniq.should eq(%w[POST GET DELETE])
        nil
      end)
    end

    it "ends the session once even if the server refuses deletion and the client closes again" do
      with_sessions.call(->(stub : HTTPSpec::Stub, _ended : Array(String)) do
        http = CrystalLLM::MCP::HTTP.new(stub.url, headers: {"Authorization" => "Bearer secret"})
        client = CrystalLLM::MCP::Client.new(http)
        stub.on("DELETE") { HTTPSpec::Answer.new(405) }
        client.request("tools/list")

        http.session.should eq("session-1")
        client.close
        http.session.should be_nil
        client.close

        stub.count("DELETE", headers: {"Mcp-Session-Id" => "session-1", "MCP-Protocol-Version" => "2025-06-18",
                                       "Authorization" => "Bearer secret"}).should eq(1)
        client.request("tools/list")
        initializations.call(stub).should eq(2)
        nil
      end)
    end
  end

  it "hands a request in a JSON body to the receiver once" do
    received = [] of HTTPSpec::Message
    stream = CrystalLLM::MCP::HTTP::Stream.new(JSON::Any.new("call"), ->(message : HTTPSpec::Message) { received << message; nil })
    stream.feed({jsonrpc: "2.0", id: "ping-1", method: "ping"}.to_json.to_slice)

    3.times { stream.answer }

    received.map(&.["id"]).should eq([JSON::Any.new("ping-1")])
  end

  describe "streams that end before the answer" do
    describe "with a 2026-07-28 server" do
      with_modern = ->(block : Proc(HTTPSpec::Stub, Nil)) do
        HTTPSpec.with_stub do |stub|
          stub.stub_method("server/discover", result: HTTPSpec.discover_result)
          block.call(stub)
        end
      end

      idempotent_client = ->(stub : HTTPSpec::Stub, names : Array(String)) do
        CrystalLLM::MCP::Client.new(CrystalLLM::MCP::HTTP.new(stub.url, idempotent: ->(name : String?) { names.includes?(name) }))
      end

      it "sends an idempotent tool call again with a new ID" do
        with_modern.call(->(stub : HTTPSpec::Stub) do
          ids = [] of JSON::Any?
          stub.stub_method("tools/call", headers: HTTPSpec::EVENTS, body: ->(sent : HTTPSpec::Sent) do
            ids << sent.id
            ids.size == 1 ? HTTPSpec.event(HTTPSpec.progress) : HTTPSpec.event(HTTPSpec.answer(sent))
          end)

          idempotent_client.call(stub, ["slow"]).request("tools/call", HTTPSpec.params({name: "slow"}))
            .should eq(HTTPSpec.hash({content: [] of String}))
          ids.uniq.size.should eq(2)
          stub.count("GET").should eq(0)
          nil
        end)
      end

      it "gives up on an idempotent tool call after a few attempts" do
        with_modern.call(->(stub : HTTPSpec::Stub) do
          stub.stub_method("tools/call", headers: HTTPSpec::EVENTS, body: HTTPSpec.event(HTTPSpec.progress))

          expect_raises(CrystalLLM::MCP::Error, "127.0.0.1 did not answer tools/call") do
            idempotent_client.call(stub, ["slow"]).request("tools/call", HTTPSpec.params({name: "slow"}))
          end
          stub.calls.should eq(4)
          nil
        end)
      end

      it "does not send a tool call again unless it is idempotent" do
        with_modern.call(->(stub : HTTPSpec::Stub) do
          stub.stub_method("tools/call", headers: HTTPSpec::EVENTS, body: HTTPSpec.event(HTTPSpec.progress))

          expect_raises(CrystalLLM::MCP::Error, "127.0.0.1 did not answer tools/call") do
            idempotent_client.call(stub, ["other"]).request("tools/call", HTTPSpec.params({name: "deploy"}))
          end
          stub.calls.should eq(1)
          nil
        end)
      end

      it "does not send a tool call again without a way to tell it is idempotent" do
        with_modern.call(->(stub : HTTPSpec::Stub) do
          stub.stub_method("tools/call", headers: HTTPSpec::EVENTS, body: HTTPSpec.event(HTTPSpec.progress))

          expect_raises(CrystalLLM::MCP::Error, /did not answer/) do
            HTTPSpec.client(stub).request("tools/call", HTTPSpec.params({name: "deploy"}))
          end
          stub.calls.should eq(1)
          nil
        end)
      end

      it "does not send a call again for a tool whose annotations are not an object" do
        with_modern.call(->(stub : HTTPSpec::Stub) do
          stub.stub_method("tools/list", result: {tools: [{name: "lookup", annotations: [] of String}]})
          stub.stub_method("tools/call", headers: HTTPSpec::EVENTS, body: HTTPSpec.event(HTTPSpec.progress))

          expect_raises(CrystalLLM::MCP::Error, /did not answer/) { CrystalLLM.mcp(url: stub.url).call(:lookup) }
          stub.calls.should eq(1)
          nil
        end)
      end

      it "does not fetch the tools again to decide on a call" do
        with_modern.call(->(stub : HTTPSpec::Stub) do
          stub.stub_method("tools/list", result: {tools: [{name: "lookup", annotations: {idempotentHint: true}}]})
          mcp = CrystalLLM.mcp(url: stub.url)
          stub.stub_method("tools/call", headers: HTTPSpec::EVENTS, body: ->(_sent : HTTPSpec::Sent) do
            mcp.forget_tools
            HTTPSpec.event(HTTPSpec.progress)
          end)

          expect_raises(CrystalLLM::MCP::Error, /did not answer/) { mcp.call(:lookup) }
          stub.calls.should eq(1)
          nil
        end)
      end

      it "sends other requests again" do
        with_modern.call(->(stub : HTTPSpec::Stub) do
          ids = [] of JSON::Any?
          stub.stub_method("tools/list", headers: HTTPSpec::EVENTS, body: ->(sent : HTTPSpec::Sent) do
            ids << sent.id
            ids.size == 1 ? HTTPSpec.event(HTTPSpec.progress) : HTTPSpec.event(HTTPSpec.answer(sent))
          end)

          HTTPSpec.client(stub).request("tools/list").should eq(HTTPSpec.hash({content: [] of String}))
          ids.uniq.size.should eq(2)
          nil
        end)
      end

      it "sends a call again only for tools the server marks idempotent" do
        with_modern.call(->(stub : HTTPSpec::Stub) do
          tools = [{name: "lookup", annotations: {idempotentHint: true}}, {name: "deploy"}]
          stub.stub_method("tools/list", result: {tools: tools})
          stub.stub_method("tools/call", headers: HTTPSpec::EVENTS, body: HTTPSpec.event(HTTPSpec.progress))
          mcp = CrystalLLM.mcp(url: stub.url)

          expect_raises(CrystalLLM::MCP::Error, /did not answer/) { mcp.call(:lookup) }
          stub.calls.should eq(4)

          stub.reset_requests
          expect_raises(CrystalLLM::MCP::Error, /did not answer/) { mcp.call(:deploy) }
          stub.calls.should eq(1)

          stub.reset_requests
          expect_raises(CrystalLLM::MCP::Error, /did not answer/) { mcp.call(:unlisted) }
          stub.calls.should eq(1)
          nil
        end)
      end

      it "skips event data that is not a JSON-RPC message" do
        with_modern.call(->(stub : HTTPSpec::Stub) do
          stub.stub_method("tools/call", headers: HTTPSpec::EVENTS, body: ->(sent : HTTPSpec::Sent) do
            HTTPSpec.event(%("keep-alive")) + HTTPSpec.event(HTTPSpec.answer(sent))
          end)

          HTTPSpec.client(stub).request("tools/call", HTTPSpec.params({name: "slow"}))
            .should eq(HTTPSpec.hash({content: [] of String}))
          nil
        end)
      end

      it "does not send the request again after a JSON body without the answer" do
        with_modern.call(->(stub : HTTPSpec::Stub) do
          stub.stub_method("tools/call", body: {jsonrpc: "2.0", id: "another", result: {} of String => String}.to_json)

          expect_raises(CrystalLLM::MCP::Error, /did not answer/) do
            HTTPSpec.client(stub).request("tools/call", HTTPSpec.params({name: "slow"}))
          end
          stub.calls.should eq(1)
          nil
        end)
      end
    end

    describe "with an older server" do
      with_older = ->(block : Proc(HTTPSpec::Stub, Nil)) do
        HTTPSpec.with_stub do |stub|
          stub.stub_method("server/discover", status: 404, body: "")
          stub.stub_method("initialize", headers: {"Content-Type" => "application/json", "Mcp-Session-Id" => "session-1"},
            result: {protocolVersion: "2025-11-25", capabilities: {} of String => String})
          stub.stub_method("notifications/initialized", status: 202, body: "")
          block.call(stub)
        end
      end

      it "resumes the stream from its last event after the wait the server asks for" do
        with_older.call(->(stub : HTTPSpec::Stub) do
          call = nil.as(HTTPSpec::Sent?)
          stub.stub_method("tools/call", headers: HTTPSpec::EVENTS, body: ->(sent : HTTPSpec::Sent) do
            call = sent
            HTTPSpec.event(id: "event-1", retry_after: 200) + HTTPSpec.event(HTTPSpec.progress, id: "event-2")
          end)
          stub.on("GET") do
            HTTPSpec::Answer.new(200, HTTPSpec::EVENTS, HTTPSpec.event(HTTPSpec.answer(call.not_nil!), id: "event-3"))
          end
          notifications = [] of HTTPSpec::Message
          started = Time.instant

          result = HTTPSpec.client(stub).request("tools/call", HTTPSpec.params({name: "slow"})) do |message|
            notifications << message
          end

          result.should eq(HTTPSpec.hash({content: [] of String}))
          (Time.instant - started).total_seconds.should be >= 0.2
          notifications.map(&.["method"].as_s).should eq(["notifications/progress"])
          stub.count("GET", headers: {"Accept" => "text/event-stream", "Last-Event-ID" => "event-2",
                                      "Mcp-Session-Id" => "session-1", "MCP-Protocol-Version" => "2025-11-25",
                                      "Authorization" => "Bearer secret"}).should eq(1)
          stub.calls.should eq(1)
          nil
        end)
      end

      it "resumes from an event ID and wait the server sends without data" do
        with_older.call(->(stub : HTTPSpec::Stub) do
          call = nil.as(HTTPSpec::Sent?)
          stub.stub_method("tools/call", headers: HTTPSpec::EVENTS, body: ->(sent : HTTPSpec::Sent) do
            call = sent
            "#{HTTPSpec.event(HTTPSpec.progress)}id: event-2\nretry: 200\n\n"
          end)
          stub.on("GET") do
            HTTPSpec::Answer.new(200, HTTPSpec::EVENTS, HTTPSpec.event(HTTPSpec.answer(call.not_nil!), id: "event-3"))
          end
          started = Time.instant

          HTTPSpec.client(stub).request("tools/call", HTTPSpec.params({name: "slow"}))
            .should eq(HTTPSpec.hash({content: [] of String}))
          (Time.instant - started).total_seconds.should be >= 0.2
          stub.count("GET", headers: {"Last-Event-ID" => "event-2"}).should eq(1)
          nil
        end)
      end

      it "resumes again from the last event when a resumed stream carries no event ID" do
        with_older.call(->(stub : HTTPSpec::Stub) do
          call = nil.as(HTTPSpec::Sent?)
          stub.stub_method("tools/call", headers: HTTPSpec::EVENTS, body: ->(sent : HTTPSpec::Sent) do
            call = sent
            HTTPSpec.event(HTTPSpec.progress, id: "event-1", retry_after: 0)
          end)
          keepalive = HTTPSpec::Responder.new do |_sent|
            HTTPSpec::Answer.new(200, HTTPSpec::EVENTS, ": keepalive\n\n#{HTTPSpec.event(HTTPSpec.progress)}")
          end
          answered = HTTPSpec::Responder.new do |_sent|
            HTTPSpec::Answer.new(200, HTTPSpec::EVENTS, HTTPSpec.event(HTTPSpec.answer(call.not_nil!), id: "event-2"))
          end
          stub.on("GET", nil, [keepalive, answered])

          HTTPSpec.client(stub).request("tools/call", HTTPSpec.params({name: "slow"}))
            .should eq(HTTPSpec.hash({content: [] of String}))
          stub.count("GET", headers: {"Last-Event-ID" => "event-1"}).should eq(2)
          nil
        end)
      end

      it "gives up on a stream without event IDs" do
        with_older.call(->(stub : HTTPSpec::Stub) do
          stub.stub_method("tools/call", headers: HTTPSpec::EVENTS, body: HTTPSpec.event(HTTPSpec.progress))

          expect_raises(CrystalLLM::MCP::Error, /did not answer/) do
            HTTPSpec.client(stub).request("tools/call", HTTPSpec.params({name: "slow"}))
          end
          stub.count("GET").should eq(0)
          nil
        end)
      end

      it "gives up after a few resumptions" do
        with_older.call(->(stub : HTTPSpec::Stub) do
          stub.stub_method("tools/call", headers: HTTPSpec::EVENTS, body: HTTPSpec.event(id: "event-1", retry_after: 0))
          stub.on("GET") { HTTPSpec::Answer.new(200, HTTPSpec::EVENTS, HTTPSpec.event(id: "event-2", retry_after: 0)) }

          expect_raises(CrystalLLM::MCP::Error, /did not answer/) do
            HTTPSpec.client(stub).request("tools/call", HTTPSpec.params({name: "slow"}))
          end
          stub.count("GET").should eq(3)
          nil
        end)
      end

      it "gives up rather than wait longer than the timeout" do
        with_older.call(->(stub : HTTPSpec::Stub) do
          stub.stub_method("tools/call", headers: HTTPSpec::EVENTS, body: HTTPSpec.event(id: "event-1", retry_after: 3_600_000))

          expect_raises(CrystalLLM::MCP::Error, /did not answer/) do
            HTTPSpec.client(stub).request("tools/call", HTTPSpec.params({name: "slow"}))
          end
          stub.count("GET").should eq(0)
          nil
        end)
      end

      it "stops waiting when the chat is cancelled" do
        with_older.call(->(stub : HTTPSpec::Stub) do
          stub.stub_method("tools/call", headers: HTTPSpec::EVENTS, body: HTTPSpec.event(id: "event-1", retry_after: 60_000))
          stub.stub_method("notifications/cancelled", status: 202, body: "")
          client = HTTPSpec.client(stub)
          client.server
          started = Time.instant

          expect_raises(CrystalLLM::CancelledError) do
            CrystalLLM::Support::Cancellation.watch(HTTPSpec.cancelled_after(0.2)) do
              client.request("tools/call", HTTPSpec.params({name: "slow"}))
            end
          end
          (Time.instant - started).total_seconds.should be < 5
          stub.count("GET").should eq(0)
          nil
        end)
      end
    end
  end

  describe "over a real connection" do
    discovered = ->(socket : TCPSocket, request : HTTPSpec::Message) { HTTPSpec.discovered(socket, request) }

    it "returns the answer while the server keeps the stream open" do
      kept_open = ->(socket : TCPSocket, request : HTTPSpec::Message) { HTTPSpec.open_stream(socket, HTTPSpec.raw_answer(request)) }

      HTTPSpec.serve([discovered, kept_open]) do |client|
        client.request("tools/call", HTTPSpec.params({name: "slow"})).should eq(HTTPSpec.hash({content: [] of String}))
      end
    end

    it "sends an idempotent call again when the connection breaks midway" do
      broken = ->(socket : TCPSocket, _request : HTTPSpec::Message) do
        HTTPSpec.open_stream(socket, "data: #{{jsonrpc: "2.0", method: "notifications/progress", params: {} of String => String}.to_json}\n\n")
        socket.close
      end
      kept_open = ->(socket : TCPSocket, request : HTTPSpec::Message) { HTTPSpec.open_stream(socket, HTTPSpec.raw_answer(request)) }

      HTTPSpec.serve([discovered, broken, kept_open]) do |client|
        client.request("tools/call", HTTPSpec.params({name: "slow"})).should eq(HTTPSpec.hash({content: [] of String}))
      end
    end

    # Upstream runs this through a pooled Faraday adapter; Crystal's adapter
    # opens a connection per request, so this checks the client goes on
    # after abandoning a stream the server keeps open.
    describe "the deadline of a request" do
      {"keeps the stream alive" => ": ping\n\n", "sends blank lines" => "\n\n"}.each do |name, event|
        it "times out while the server only #{name}" do
          HTTPSpec.with_clock do
            discovered = ->HTTPSpec.discovered(TCPSocket, HTTPSpec::Message)
            stuck = ->(socket : TCPSocket, _request : HTTPSpec::Message) do
              HTTPSpec.write_slowly(socket, [event] * 3) { sleep 0.05.seconds }
            end

            HTTPSpec.serve([discovered, stuck], timeout: 10.0) do |client|
              expect_raises(CrystalLLM::ConnectionError, /in time/) do
                client.request("tools/call", HTTPSpec.params({name: "stuck"}))
              end
            end
          end
        end
      end

      it "waits longer than the timeout while the server reports progress" do
        HTTPSpec.with_clock do
          received = Channel(Nil).new(20)
          discovered = ->HTTPSpec.discovered(TCPSocket, HTTPSpec::Message)
          report = ->(socket : TCPSocket, request : HTTPSpec::Message) do
            events = Array.new(10) { "data: #{HTTPSpec.progress}\n\n" } << HTTPSpec.raw_answer(request)
            HTTPSpec.write_slowly(socket, events) { received.receive }
          end

          HTTPSpec.serve([discovered, report], timeout: 10.0) do |client|
            result = client.request("tools/call", HTTPSpec.params({name: "slow"})) { received.send(nil) }

            result.should eq(HTTPSpec.hash({content: [] of String}))
          end
          received.send(nil)
        end
      end
    end

    it "goes on after abandoning an open event stream" do
      keep_open = ->(socket : TCPSocket, request : HTTPSpec::Message) do
        HTTPSpec.open_stream(socket, HTTPSpec.raw_answer(request), close: true)
        sleep 2.seconds
        socket << "0\r\n\r\n"
        socket.close
    rescue IO::Error
      nil
      end

      HTTPSpec.serve([discovered, keep_open, keep_open]) do |client|
        client.request("tools/call", HTTPSpec.params({name: "slow"})).should eq(HTTPSpec.hash({content: [] of String}))
        client.request("tools/call", HTTPSpec.params({name: "slow"})).should eq(HTTPSpec.hash({content: [] of String}))
      end
    end
  end

  describe "listening over a real connection" do
    capabilities = {tools: {listChanged: true}, resources: {subscribe: true}}

    modern_server = ->(listen : Proc(MCPStreams::Request, MCPStreams::Reply, Nil)) do
      MCPStreams::Server.new do |request, reply|
        case request.rpc_method
        when "server/discover"
          reply.json({result: {supportedVersions: ["2026-07-28"], capabilities: capabilities}})
        when "subscriptions/listen" then listen.call(request, reply)
        when "tools/list"           then reply.json({result: {tools: [] of String}})
        end
      end
    end

    acknowledging_server = -> do
      modern_server.call(->(request : MCPStreams::Request, reply : MCPStreams::Reply) do
        body = request.body.not_nil!
        reply.stream({jsonrpc: "2.0", method: "notifications/subscriptions/acknowledged",
                      params: {_meta: {"io.modelcontextprotocol/subscriptionId" => body["id"]},
                               notifications: body.dig?("params", "notifications")}})
        nil
      end)
    end

    legacy_server = ->(events : Bool) do
      MCPStreams::Server.new do |request, reply|
        case request.verb == "GET" ? "GET" : request.rpc_method
        when "server/discover" then reply.status(404)
        when "initialize"
          reply.json({result: {protocolVersion: "2025-06-18", capabilities: capabilities}},
            headers: {"Mcp-Session-Id" => "session-1"})
        when "GET"                         then events ? reply.stream : reply.status(405)
        when "resources/subscribe", "ping" then reply.json({result: {} of String => String})
        else                                    reply.status(202)
        end
      end
    end

    changed = ->(server : MCPStreams::Server, method : String, params : Hash(String, String)) do
      id = server.requests_for("subscriptions/listen").last.body.not_nil!["id"]
      meta = {"io.modelcontextprotocol/subscriptionId" => id}
      server.push({jsonrpc: "2.0", method: method, params: HTTPSpec.any(params).as_h.merge({"_meta" => HTTPSpec.any(meta)})})
    end

    listening = ->(server : MCPStreams::Server, mcp : CrystalLLM::MCP, block : Proc(Nil)) do
      block.call
  ensure
    mcp.close
    server.close
    end

    # Upstream waits five seconds. A reconnection that meets the stalled
    # connection described at HTTPSpec.reach waits out a timeout first, so
    # these wait longer.
    eventually = ->(block : Proc(Bool)) { MCPSpec.eventually(20.0) { block.call }.should be_true }

    describe "with a 2026-07-28 server" do
      it "subscribes on a stream that stays open, with the standard headers" do
        server = acknowledging_server.call
        ListenSpec.reset(server.url)
        mcp = ListeningMCP.new
        listening.call(server, mcp, -> do
          mcp.listen(resources: ["file:///notes.md"])

          listen = server.requests_for("subscriptions/listen").first
          listen.headers["mcp-method"].should eq("subscriptions/listen")
          listen.headers["mcp-protocol-version"].should eq("2026-07-28")
          listen.body.not_nil!.dig("params", "notifications")
            .should eq(HTTPSpec.any({toolsListChanged: true, resourceSubscriptions: ["file:///notes.md"]}))

          changed.call(server, "notifications/resources/updated", {"uri" => "file:///notes.md"})
          ListenSpec.next_change.as(CrystalLLM::MCP::Resource).uri.should eq("file:///notes.md")
          nil
        end)
      end

      it "runs after_change when the resource list changes, and not for notifications it does not know" do
        server = acknowledging_server.call
        ListenSpec.reset(server.url)
        mcp = ListeningMCP.new
        listening.call(server, mcp, -> do
          mcp.listen

          changed.call(server, "notifications/message", {"level" => "info"})
          changed.call(server, "notifications/resources/list_changed", {} of String => String)
          changed.call(server, "notifications/tools/list_changed", {} of String => String)

          [ListenSpec.next_change, ListenSpec.next_change].should eq(%w[resources tools])
          nil
        end)
      end

      it "keeps a subscription the server leaves quiet for longer than the timeout" do
        server = acknowledging_server.call
        ListenSpec.reset(server.url)
        mcp = QuietMCP.new
        listening.call(server, mcp, -> do
          mcp.listen

          sleep 1.second
          changed.call(server, "notifications/tools/list_changed", {} of String => String)

          ListenSpec.next_change.should eq("tools")
          server.requests_for("subscriptions/listen").size.should eq(1)
          nil
        end)
      end

      it "holds 120 listeners until they close" do
        server = acknowledging_server.call
        ListenSpec.reset(server.url)
        heard = [] of CrystalLLM::MCP::Change
        listeners = Array.new(120) do
          CrystalLLM.mcp(url: server.url).tap(&.listen(concurrency: :fibers) { |change| heard << change; nil })
        end
        begin
          changed.call(server, "notifications/tools/list_changed", {} of String => String)
          eventually.call(-> { heard.size == 120 })
          listeners.each(&.close)

          heard.uniq.should eq(["tools"])
          eventually.call(-> { server.open_streams.zero? })
        ensure
          listeners.each(&.close)
          server.close
        end
      end

      it "listens in the calling fiber with concurrency: false" do
        server = acknowledging_server.call
        ListenSpec.reset(server.url)
        heard = [] of CrystalLLM::MCP::Change
        finished = Channel(Nil).new(20)
        listeners = Array.new(20) { CrystalLLM.mcp(url: server.url) }
        begin
          listeners.each do |mcp|
            spawn do
              mcp.listen(concurrency: false) { |change| heard << change; mcp.close }
            ensure
              finished.send(nil)
            end
          end
          eventually.call(-> { server.open_streams == 20 })
          changed.call(server, "notifications/tools/list_changed", {} of String => String)
          20.times { finished.receive }

          heard.should eq(["tools"] * 20)
        ensure
          listeners.each(&.close)
          server.close
        end
      end

      it "runs callbacks that call the server while the stream stays open" do
        server = acknowledging_server.call
        ListenSpec.reset(server.url)
        mcp = SizingMCP.new
        listening.call(server, mcp, -> do
          mcp.listen

          changed.call(server, "notifications/tools/list_changed", {} of String => String)

          [ListenSpec.next_change, ListenSpec.next_change].should eq(["tools", 0])
          server.open_streams.should eq(1)
          nil
        end)
      end

      it "ignores the comments a server sends to keep the stream alive" do
        server = acknowledging_server.call
        ListenSpec.reset(server.url)
        mcp = ListeningMCP.new
        listening.call(server, mcp, -> do
          mcp.listen

          server.write_event(": keepalive")
          changed.call(server, "notifications/tools/list_changed", {} of String => String)

          ListenSpec.next_change.should eq("tools")
          nil
        end)
      end

      it "closes the stream when the MCP closes" do
        server = acknowledging_server.call
        ListenSpec.reset(server.url)
        mcp = ListeningMCP.new
        listening.call(server, mcp, -> do
          mcp.listen

          mcp.close

          eventually.call(-> { server.open_streams.zero? })
          nil
        end)
      end

      it "subscribes again for the same changes when the connection drops" do
        server = acknowledging_server.call
        ListenSpec.reset(server.url)
        mcp = ListeningMCP.new
        listening.call(server, mcp, -> do
          log = capture_log do
            mcp.listen

            server.drop

            eventually.call(-> { server.requests_for("subscriptions/listen").size > 1 })
            renewed = server.requests_for("subscriptions/listen")[1]
            renewed.body.not_nil!.dig("params", "notifications").should eq(HTTPSpec.any({toolsListChanged: true}))
            changed.call(server, "notifications/tools/list_changed", {} of String => String)
            ListenSpec.next_change.should eq("tools")
          end
          log.lines.count(&.includes?("WARN")).should eq(1)
          nil
        end)
      end

      it "subscribes again for the same changes when the server ends the subscription" do
        server = acknowledging_server.call
        ListenSpec.reset(server.url)
        mcp = ListeningMCP.new
        listening.call(server, mcp, -> do
          mcp.listen

          server.finish

          eventually.call(-> { server.requests_for("subscriptions/listen").size > 1 })
          renewed = server.requests_for("subscriptions/listen")[1]
          renewed.body.not_nil!.dig("params", "notifications").should eq(HTTPSpec.any({toolsListChanged: true}))
          nil
        end)
      end
    end

    describe "with a 2026-07-28 server that does not know subscriptions/listen" do
      it "raises" do
        server = modern_server.call(->(_request : MCPStreams::Request, reply : MCPStreams::Reply) do
          reply.json({error: {code: -32_601, message: "Method not found"}}, status: 404)
          nil
        end)
        ListenSpec.reset(server.url)
        mcp = ListeningMCP.new
        listening.call(server, mcp, -> do
          expect_raises(CrystalLLM::MCP::Error, "Method not found") { mcp.listen }
          nil
        end)
      end
    end

    describe "with a server that predates 2026-07-28" do
      it "subscribes to resources, listens on the session stream, and answers pings" do
        server = legacy_server.call(true)
        ListenSpec.reset(server.url)
        mcp = ListeningMCP.new
        listening.call(server, mcp, -> do
          mcp.listen(resources: ["file:///notes.md"])

          server.requests_for("resources/subscribe").map(&.body.not_nil!.dig("params", "uri").as_s)
            .should eq(["file:///notes.md"])
          eventually.call(-> { server.open_streams == 1 })
          get = server.requests.find! { |request| request.verb == "GET" }
          get.headers["mcp-session-id"].should eq("session-1")
          get.headers["accept"].should eq("text/event-stream")

          server.push({jsonrpc: "2.0", id: "ping-1", method: "ping"})
          server.push({jsonrpc: "2.0", method: "notifications/resources/updated", params: {uri: "file:///notes.md"}})

          ListenSpec.next_change.as(CrystalLLM::MCP::Resource).uri.should eq("file:///notes.md")
          pong = nil.as(MCPStreams::Request?)
          eventually.call(-> do
            pong = server.requests.find { |request| request.body.try(&.as_h?).try(&.["id"]?) == JSON::Any.new("ping-1") }
            !pong.nil?
          end)
          pong.not_nil!.body.not_nil!["result"].should eq(HTTPSpec.any({} of String => String))
          pong.not_nil!.headers["mcp-session-id"].should eq("session-1")
          nil
        end)
      end
    end

    describe "with a server that predates 2026-07-28 and ends the session" do
      it "starts a new session and subscribes again" do
        sessions = 0
        server = MCPStreams::Server.new do |request, reply|
          case request.verb == "GET" ? "GET" : request.rpc_method
          when "server/discover" then reply.status(404)
          when "initialize"
            sessions += 1
            reply.json({result: {protocolVersion: "2025-06-18", capabilities: {resources: {subscribe: true}}}},
              headers: {"Mcp-Session-Id" => "session-#{sessions}"})
          when "GET"                         then request.headers["mcp-session-id"]? == "session-1" ? reply.status(404) : reply.stream
          when "resources/subscribe", "ping" then reply.json({result: {} of String => String})
          else                                    reply.status(202)
          end
        end
        ListenSpec.reset(server.url)
        mcp = ListeningMCP.new
        listening.call(server, mcp, -> do
          mcp.listen(resources: ["file:///notes.md"])

          eventually.call(-> { server.open_streams == 1 })

          server.requests_for("resources/subscribe").map(&.headers["mcp-session-id"])
            .should eq(%w[session-1 session-2])
          nil
        end)
      end
    end

    describe "with a server that predates 2026-07-28 and asks the client something mid-call" do
      it "answers right away, pings with a result and everything else with method not found" do
        asks = {"ping-1" => "ping", "roots-1" => "roots/list", "sample-1" => "sampling/createMessage",
                "elicit-1" => "elicitation/create"}
        server = MCPStreams::Server.new do |request, reply|
          case request.rpc_method
          when "server/discover" then reply.status(404)
          when "initialize"
            reply.json({result: {protocolVersion: "2025-06-18", capabilities: {tools: {} of String => String}}},
              headers: {"Mcp-Session-Id" => "session-1"})
          when "tools/list" then reply.json({result: {tools: [{name: "deploy", inputSchema: {type: "object"}}]}})
          when "tools/call"
            reply.stream(*Tuple(HTTPSpec::Message, HTTPSpec::Message, HTTPSpec::Message, HTTPSpec::Message).from(
              asks.map { |id, method| HTTPSpec.hash({jsonrpc: "2.0", id: id, method: method, params: {} of String => String}) }))
          else reply.status(202)
          end
        end
        mcp = CrystalLLM.mcp(url: server.url, timeout: 5)
        answers = -> do
          server.requests.select do |request|
            request.verb == "POST" && asks.has_key?(request.body.try(&.as_h?).try(&.["id"]?).try(&.as_s?))
          end
        end
        listening.call(server, mcp, -> do
          call = Channel(CrystalLLM::MCP::Result | Exception).new(1)
          spawn do
            call.send(mcp.call(:deploy))
          rescue error
            call.send(error)
          end

          eventually.call(-> { answers.call.size == asks.size })
          replies = answers.call
          call_id = server.requests_for("tools/call").first.body.not_nil!["id"]
          server.push({jsonrpc: "2.0", id: call_id, result: {content: [{type: "text", text: "Deployed"}]}})

          result = select
          when value = call.receive then value
          when timeout(5.seconds) then raise "the call did not finish"
          end
          result.as(CrystalLLM::MCP::Result).text.should eq("Deployed")
          replies.to_h { |request|
            body = request.body.not_nil!
            {body["id"].as_s, body["result"]? || body["error"]}
          }.should eq({"ping-1"   => HTTPSpec.any({} of String => String),
                       "roots-1"  => HTTPSpec.any({code: -32_601, message: "Method not found"}),
                       "sample-1" => HTTPSpec.any({code: -32_601, message: "Method not found"}),
                       "elicit-1" => HTTPSpec.any({code: -32_601, message: "Method not found"})})
          replies.map(&.headers["mcp-session-id"]).uniq.should eq(["session-1"])
          nil
        end)
      end
    end

    describe "with a server that predates 2026-07-28 and offers no event stream" do
      it "stops listening instead of asking again" do
        server = legacy_server.call(false)
        ListenSpec.reset(server.url)
        mcp = ListeningMCP.new
        listening.call(server, mcp, -> do
          mcp.listen

          sleep 0.2.seconds

          server.requests.count { |request| request.verb == "GET" }.should eq(1)
          nil
        end)
      end
    end
  end

  describe "when an event stream answers before its headers are known" do
    answer = "data: #{{jsonrpc: "2.0", id: "1", result: {} of String => String}.to_json}\n\n"
    new_stream = -> { CrystalLLM::MCP::HTTP::Stream.new(JSON::Any.new("1"), ->(_message : HTTPSpec::Message) { nil }) }

    it "reads on until the response ends, so its session is not lost" do
      stream = new_stream.call
      stream.feed(answer.to_slice)

      headers = ::HTTP::Headers{"mcp-session-id" => "abc"}
      response = CrystalLLM::Transport::Response.new(status: 200, headers: headers)
      stream.read { response }.headers["mcp-session-id"].should eq("abc")
    end

    it "counts a timeout after the answer as the end of the stream" do
      stream = new_stream.call
      stream.feed(answer.to_slice)

      stream.read { raise IO::TimeoutError.new("timed out") }.should be(stream)
    end

    it "raises a timeout before the answer" do
      stream = new_stream.call

      expect_raises(IO::TimeoutError) { stream.read { raise IO::TimeoutError.new("timed out") } }
    end

    it "stops at the answer when the headers came with the chunk" do
      stream = new_stream.call
      env = CrystalLLM::Transport::Env.new("post", URI.parse("http://127.0.0.1/mcp"),
        response_headers: ::HTTP::Headers{"mcp-session-id" => "abc"})

      expect_raises(CrystalLLM::MCP::HTTP::Stream::Abandoned) { stream.feed(answer.to_slice, env) }
    end
  end

  describe "the deadline of a stream" do
    progress = {jsonrpc: "2.0", method: "notifications/progress", params: {} of String => String}
    reply = {jsonrpc: "2.0", id: "1", result: {} of String => String}.to_json
    ping = ": ping\n\n"

    around_each { |example| HTTPSpec.with_clock { example.run } }

    it "passes while only blank chunks of an event stream arrive" do
      stream = HTTPSpec.timed(10.0)
      HTTPSpec.feed_at(stream, 10, "\n", HTTPSpec::EVENTS_ENV)
      expect_raises(IO::TimeoutError, /in time/) { HTTPSpec.feed_at(stream, 11, " \r\n", HTTPSpec::EVENTS_ENV) }
    end

    it "passes while only a byte order mark and white space of an event stream arrive" do
      stream = HTTPSpec.timed(10.0)
      HTTPSpec.feed_at(stream, 10, HTTPSpec::LATE, HTTPSpec::EVENTS_ENV)
      expect_raises(IO::TimeoutError, /in time/) { HTTPSpec.feed_at(stream, 11, "\r\n", HTTPSpec::EVENTS_ENV) }
    end

    it "waits for blank chunks to show what they are when the headers are unknown" do
      stream = HTTPSpec.timed(10.0)
      HTTPSpec.feed_at(stream, 6, "\n")
      HTTPSpec.feed_at(stream, 12, "\n")
      HTTPSpec.feed_at(stream, 15, reply)

      stream.answer.not_nil!["result"].should eq({} of String => String)
    end

    it "never passes on a stream without a timeout" do
      stream = HTTPSpec.timed(nil)
      HTTPSpec.feed_at(stream, 1_000_000, "\n")
      HTTPSpec.feed_at(stream, 2_000_000, ping)
      HTTPSpec.feed_at(stream, 3_000_000, HTTPSpec.data(progress))
    end

    it "does not apply to a JSON body that is arriving" do
      stream = HTTPSpec.timed(10.0)
      HTTPSpec.feed_at(stream, 5, "\n")
      HTTPSpec.feed_at(stream, 15, reply[0, 10])
      HTTPSpec.feed_at(stream, 30, "\n")
      HTTPSpec.feed_at(stream, 45, reply[10..])

      stream.answer.not_nil!["result"].should eq({} of String => String)
    end

    it "does not apply to a JSON body that starts with white space" do
      stream = HTTPSpec.timed(10.0)
      HTTPSpec.feed_at(stream, 6, "\n", HTTPSpec::JSON_ENV)
      HTTPSpec.feed_at(stream, 12, "\n", HTTPSpec::JSON_ENV)
      HTTPSpec.feed_at(stream, 15, reply)

      stream.answer.not_nil!["result"].should eq({} of String => String)
    end

    it "counts from when a message arrives, not from when it is handled" do
      stream = HTTPSpec.timed(10.0) { HTTPSpec.ahead += 6; nil }
      HTTPSpec.feed_at(stream, 6, HTTPSpec.data(progress))

      expect_raises(IO::TimeoutError, /in time/) { HTTPSpec.feed_at(stream, 17, ping) }
    end

    it "counts messages that arrive together from when they arrive" do
      stream = HTTPSpec.timed(10.0) { HTTPSpec.ahead += 6; nil }
      HTTPSpec.feed_at(stream, 6, HTTPSpec.data(progress) * 2)

      expect_raises(IO::TimeoutError, /in time/) { HTTPSpec.feed_at(stream, 17, ping) }
    end

    {
      "a string" => %("keep-alive"), "a number" => "1", "null" => "null", "an empty batch" => "[]",
      "a batch without a message" => %(["keep-alive", 1, null, [{}]]),
    }.each do |name, payload|
      it "does not move for #{name}" do
        stream = HTTPSpec.timed(10.0)
        HTTPSpec.feed_at(stream, 6, "data: #{payload}\n\n")

        expect_raises(IO::TimeoutError, /in time/) { HTTPSpec.feed_at(stream, 11, ping) }
      end
    end

    {"a message" => progress.to_json, "a batch that holds a message among other data" => %(["keep-alive", #{progress.to_json}])}.each do |name, payload|
      it "moves for #{name}" do
        stream = HTTPSpec.timed(10.0)
        HTTPSpec.feed_at(stream, 6, "data: #{payload}\n\n")

        HTTPSpec.feed_at(stream, 16, ping)
        expect_raises(IO::TimeoutError, /in time/) { HTTPSpec.feed_at(stream, 17, ping) }
      end
    end

    it "passes before a message that arrives after it" do
      stream = HTTPSpec.timed(10.0)
      HTTPSpec.feed_at(stream, 6, ping)

      expect_raises(IO::TimeoutError, /in time/) { HTTPSpec.feed_at(stream, 12, HTTPSpec.data(progress)) }
    end
  end

  describe "when a body starts with a byte order mark" do
    bom = "\uFEFF"
    reply = {jsonrpc: "2.0", id: "1", result: {ok: true}}.to_json
    fed = ->(chunks : Array(Bytes)) do
      stream = CrystalLLM::MCP::HTTP::Stream.new(JSON::Any.new("1"), ->(_message : HTTPSpec::Message) { nil })
      chunks.each { |chunk| stream.feed(chunk) }
      stream
    end

    it "reads a JSON answer after it" do
      fed.call(["#{bom}#{reply}".to_slice]).answer.should eq(JSON.parse(reply).as_h)
    end

    it "waits until it can tell a mark split across chunks from the body" do
      stream = fed.call([HTTPSpec::LATE[0, 2], HTTPSpec::LATE[2, 1], reply.to_slice])
      stream.answer.not_nil!["result"].should eq({"ok" => true})
    end

    it "waits for the body after a mark and white space" do
      stream = fed.call([HTTPSpec::LATE, "\r\n".to_slice, reply.to_slice])
      stream.answer.not_nil!["result"].should eq({"ok" => true})
    end

    it "reads the answer of a request" do
      HTTPSpec.with_stub do |stub|
        stub.on("POST") { HTTPSpec::Answer.new(body: "#{bom}#{reply}") }
        message = HTTPSpec.hash({jsonrpc: "2.0", id: "1", method: "tools/list"})

        answer = CrystalLLM::MCP::HTTP.new(stub.url).request(message, version: CrystalLLM::MCP::Client::VERSION) { nil }

        answer["result"].should eq({"ok" => true})
      end
    end

    it "drops only one mark from an event stream" do
      fed.call(["#{bom}#{bom}data: #{reply}\n\n".to_slice]).answer.should be_nil
    end

    it "counts a body that ends before it can be told apart as interrupted" do
      fed.call([HTTPSpec::LATE]).interrupted?.should be_true
    end

    it "does not count a blank body as interrupted" do
      fed.call([" \n".to_slice]).interrupted?.should be_false
    end

    it "reads an event stream after it" do
      fed.call(["#{bom}data: #{reply}\n\n".to_slice]).answer.not_nil!["result"].should eq({"ok" => true})
    end
  end

  it "keeps only the answers of a stream, so one that stays open does not grow" do
    stream = CrystalLLM::MCP::HTTP::Stream.new(JSON::Any.new("listen-1"), ->(_message : HTTPSpec::Message) { nil })
    event = "data: #{{jsonrpc: "2.0", method: "notifications/tools/list_changed"}.to_json}\n\n"

    100.times { stream.feed(event.to_slice) }

    stream.replies.should be_empty
  end

  it "has no session to end with a 2026-07-28 server" do
    HTTPSpec.with_stub do |stub|
      stub.stub_method("server/discover", result: HTTPSpec.discover_result)
      client = HTTPSpec.client(stub)
      client.server

      client.close

      stub.count("DELETE").should eq(0)
    end
  end

  it "uses a result the server sends with an error status" do
    HTTPSpec.with_stub do |stub|
      stub.stub_method("server/discover", result: HTTPSpec.discover_result)
      stub.stub_method("tools/list", status: 403, result: {tools: [{name: "search"}]})

      HTTPSpec.client(stub).request("tools/list").should eq(HTTPSpec.hash({tools: [{name: "search"}]}))
    end
  end

  it "raises UnauthorizedError when the server wants credentials" do
    HTTPSpec.with_stub do |stub|
      stub.stub_method("server/discover", status: 401, body: "")

      expect_raises(CrystalLLM::UnauthorizedError, "127.0.0.1 requires authorization") { HTTPSpec.client(stub).server }
    end
  end

  describe "network failures" do
    it "raises ConnectionError with the transport's error as its cause" do
      client = CrystalLLM::MCP::Client.new(CrystalLLM::MCP::HTTP.new(HTTPSpec.closed_port_url))

      error = expect_raises(CrystalLLM::ConnectionError) { client.server }
      error.cause.should be_a(IO::Error)
      error.timeout?.should be_false
    end

    it "tells a timeout apart" do
      HTTPSpec.with_stub do |stub|
        stub.on("POST") do
          sleep 1.second
          HTTPSpec::Answer.new(204)
        end
        client = CrystalLLM::MCP::Client.new(CrystalLLM::MCP::HTTP.new(stub.url, timeout: 0.2))

        error = expect_raises(CrystalLLM::ConnectionError) { client.server }
        error.timeout?.should be_true
      end
    end

    it "raises ConnectionError when the session stream of an older server cannot connect" do
      http = CrystalLLM::MCP::HTTP.new(HTTPSpec.closed_port_url)

      error = expect_raises(CrystalLLM::ConnectionError) { http.listen(nil, version: "2025-06-18") { } }
      error.cause.should be_a(IO::Error)
    end

    it "keeps a transport error that a notification callback raised" do
      HTTPSpec.with_stub do |stub|
        stub.stub_method("server/discover", result: HTTPSpec.discover_result)
        stub.stub_method("tools/call", headers: HTTPSpec::EVENTS, body: ->(_sent : HTTPSpec::Sent) do
          "data: #{HTTPSpec.progress}\n\n"
        end)
        timeout = IO::TimeoutError.new("another service timed out")

        error = expect_raises(IO::TimeoutError) do
          HTTPSpec.client(stub).request("tools/call", HTTPSpec.params({name: "slow"})) { raise timeout }
        end
        error.should be(timeout)
      end
    end

    it "raises ConnectionError when a subscription cannot connect" do
      http = CrystalLLM::MCP::HTTP.new(HTTPSpec.closed_port_url)
      message = HTTPSpec.hash({jsonrpc: "2.0", id: "listen-1", method: "subscriptions/listen", params: {} of String => String})

      expect_raises(CrystalLLM::ConnectionError) do
        http.listen(message, version: CrystalLLM::MCP::Client::VERSION) { }
      end
    end
  end

  it "resolves callable headers on every request" do
    HTTPSpec.with_stub do |stub|
      tokens = %w[first second].each
      headers = ->(_verb : String) { {"Authorization" => tokens.next.as(String)} }
      client = CrystalLLM::MCP::Client.new(CrystalLLM::MCP::HTTP.new(stub.url, headers: headers))
      stub.stub_method("server/discover", result: HTTPSpec.discover_result)
      stub.stub_method("tools/list", result: {tools: [] of String})

      client.request("tools/list")

      stub.count(headers: {"Authorization" => "second"}).should eq(1)
    end
  end
end
