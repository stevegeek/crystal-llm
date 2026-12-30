# ported from spec/ruby_llm/chat_mcp_unreachable_spec.rb @ ruby_llm 2.3.0.
# ruby_llm stubs `provider.complete`; these examples script the provider,
# whose calls record the messages and tools each request sent. A server
# whose process exits is `sh -c "exit 1"`. Where ruby_llm stubs
# `MCP#call_tool` to raise, the server's transport raises the error for every
# request but the discovery and the tool listing, and where it stubs
# `MCP#tools` to raise, a subclass's `tools` raises. The task that "still
# raises when checking on a task fails" checks on says it is working, so
# checking on it reaches the transport. Handlers, fixed
# arguments, and wrap methods are declared on a class of their own. The
# context that gives up sooner gives up after 1 second, the shortest
# `request_timeout` there is (it counts whole seconds), so the server takes
# longer than that to list its tools. "reports an outage once when chats
# find it at the same time" lets two fibers find it at once, where ruby_llm
# stubs `Outages.down?`. ruby_llm shortens `MCP::Outages::BACKOFF`, a
# constant, and sleeps; here `Outages.pass` moves the clock on.
#
# Not ported:
# - "when the server never answers" (its four examples stub
#   `MCP::Client::DISCOVERY_TIMEOUT`, a constant).
# - "still offers the tools when that context uses an adapter that refuses
#   the address" (there is no `faraday_adapter`).
# - "keeps the backoff for other contexts when the TLS settings change in
#   place afterwards" (`Transport::SSLOptions` is a value, which cannot
#   change in place).

require "./spec_helper"
require "./support/chat_helpers"
require "./support/mcp_helpers"

module CrystalLLM::MCP::Outages
  # Brings the end of every backoff *span* closer, as if it had passed.
  def self.pass(span : Time::Span) : Nil
    @@lock.synchronize { @@retry_at.transform_values! { |retry_at| retry_at - span } }
  end
end

module ChatMCPUnreachableSpec
  @@servers = [] of TCPServer
  @@bound = [] of TCPSocket

  def self.ok : CrystalLLM::Message
    CrystalLLM::Message.new(role: :assistant, content: "Done", input_tokens: 1, output_tokens: 1)
  end

  # Scripts the provider to answer every request with "Done", and returns
  # the requests it receives.
  def self.script : Array(ChatSpec::Call)
    ChatSpec.script(Array.new(20) { ok.as(ChatSpec::Reply) })
  end

  def self.chat : CrystalLLM::Chat
    ChatSpec.scripted_chat
  end

  # A port that refuses connections for the whole example: the socket keeps
  # it bound without listening, so no server started later, in this process
  # or another, can be given it.
  def self.closed_port : Int32
    socket = TCPSocket.new(Socket::Family::INET)
    @@bound << socket
    socket.bind(Socket::IPAddress.new("127.0.0.1", 0))
    socket.local_address.port
  end

  # A server that answers every request with *status*, *headers*, and *body*.
  def self.answering(status : String, headers = {} of String => String, body : String = "{}") : String
    server = TCPServer.new("127.0.0.1", 0)
    @@servers << server
    spawn do
      while socket = server.accept?
        respond(socket, status, headers, body)
      end
    end
    "http://127.0.0.1:#{server.local_address.port}/mcp"
  end

  private def self.respond(socket : TCPSocket, status : String, headers : Hash(String, String), body : String) : Nil
    head = ""
    while line = socket.gets(chomp: false)
      head += line
      break if head.ends_with?("\r\n\r\n")
    end
    return unless head.ends_with?("\r\n\r\n")

    length = head[/content-length: (\d+)/i, 1]?.try(&.to_i) || 0
    socket.read_fully(Bytes.new(length)) if length > 0
    fields = headers.merge({"Content-Type" => "application/json", "Content-Length" => body.bytesize.to_s,
                            "Connection" => "close"}).map { |name, value| "#{name}: #{value}\r\n" }.join
    socket << "HTTP/1.1 #{status}\r\n#{fields}\r\n#{body}"
    socket.flush
  rescue IO::Error
  ensure
    socket.close rescue nil
  end

  def self.close_servers : Nil
    @@servers.reverse_each(&.close)
    @@servers.clear
    @@bound.each(&.close)
    @@bound.clear
  end

  def self.elapsed(& : ->) : Float64
    started = Time.instant
    yield
    (Time.instant - started).total_seconds
  end

  def self.system_note(call : ChatSpec::Call) : CrystalLLM::Message?
    call.messages.find(&.role.==("system"))
  end

  # The fixture server reached through a transport that raises `error` from
  # every request but the discovery and the tool listing, as ruby_llm's
  # stubbed `call_tool` does.
  class FailingTransport < CrystalLLM::MCP::Transport
    property error : Exception? = nil
    getter failures = 0

    def initialize
      @stdio = MCPSpec.stdio
    end

    def request(message : Message, *, version : String? = nil, timeout : Float64? = nil,
                headers : Hash(String, String) = {} of String => String, &on_notification : Message ->) : Message
      error = @error
      unless error.nil? || %w[server/discover tools/list].includes?(message["method"]?.try(&.as_s?))
        @failures += 1
        raise error
      end

      @stdio.request(message, version: version, timeout: timeout, headers: headers) { |note| on_notification.call(note) }
    end

    def notify(message : Message, *, version : String? = nil) : Nil
      @stdio.notify(message, version: version)
    end

    def cancel(notification : Message, *, version : String? = nil) : Nil
      @stdio.cancel(notification, version: version)
    end

    def close : Nil
      @stdio.close
    end
  end

  class_property transport = FailingTransport.new

  class Files < CrystalLLM::MCP
    transport { ChatMCPUnreachableSpec.transport }
  end

  class HandledFiles < Files
    rescue_from(CrystalLLM::MCP::Error) { |failure| {error: "Handled #{failure.message}"} }
  end

  class FixedFiles < Files
    tool :echo, fixed_arguments: {text: -> { raise CrystalLLM::ConnectionError.new("database down") }}
  end

  class WrappedFiles < Files
    tool :echo, wrap: ->(_result : CrystalLLM::MCP::Result) { raise CrystalLLM::ConnectionError.new("cache down") }
  end

  # The fixture server, run as a command so that every object of the class
  # shares its backoff.
  class Fixture < CrystalLLM::MCP
    command MCPSpec.server
  end

  # The same server, whose tool listing fails.
  class FailingFixture < Fixture
    def tools : Array(CrystalLLM::Tool)
      raise CrystalLLM::ConnectionError.new("down")
    end
  end

  # The same server, whose tool listing fails until it is back.
  class RecoveringFixture < Fixture
    property? back = false

    def tools : Array(CrystalLLM::Tool)
      back? ? super : raise CrystalLLM::ConnectionError.new("down")
    end
  end

  # Whether a server that answers with *status* and *headers* still sits out
  # once the usual backoff has passed.
  def self.down_after_backoff?(status : String, headers = {} of String => String) : Bool
    CrystalLLM::MCP::Outages.clear
    server = CrystalLLM.mcp(url: answering(status, headers), name: "linear")
    CrystalLLM::MCP::Outages.tools(server)
    CrystalLLM::MCP::Outages.down?(server).should be_true
    CrystalLLM::MCP::Outages.pass((CrystalLLM::MCP::Outages::BACKOFF + 1).seconds)
    CrystalLLM::MCP::Outages.down?(server)
  end

  # A transport that refuses the credentials.
  class Refusing < CrystalLLM::MCP::Transport
    def request(message : Message, *, version : String? = nil, timeout : Float64? = nil,
                headers : Hash(String, String) = {} of String => String, &on_notification : Message ->) : Message
      # The block is called somewhere: without that, Crystal 1.21's code
      # generator crashes on this file.
      on_notification.call(message) if message["method"]? == "notifications/none"
      raise CrystalLLM::UnauthorizedError.new("no")
    end

    def notify(message : Message, *, version : String? = nil) : Nil
    end

    def cancel(notification : Message, *, version : String? = nil) : Nil
    end

    def close : Nil
    end
  end

  def self.unavailable(status : Int32) : CrystalLLM::MCP::Error
    CrystalLLM::MCP::Error.new("HTTP #{status}", response: CrystalLLM::Transport::Response.new(status: status))
  end

  # A chat whose model calls echo once, with the server's transport failing
  # with *error*.
  def self.failing_with(server : CrystalLLM::MCP, error : Exception) : CrystalLLM::Message
    transport.error = error
    call = ChatSpec.tool_call_message({"call_1", "echo", {"text" => JSON::Any.new("hi")}})
    ChatSpec.script([call.as(ChatSpec::Reply)] + Array.new(5) { ok.as(ChatSpec::Reply) })
    @@failing_chat = ChatSpec.scripted_chat.with_mcp(server)
    failing_chat.ask("Echo hi")
  end

  class_getter! failing_chat : CrystalLLM::Chat

  def self.tool_result : String?
    failing_chat.messages.find!(&.role.==("tool")).content
  end

  def self.echo(server : CrystalLLM::MCP) : CrystalLLM::Tool
    server.tools.find!(&.name.==("echo"))
  end
end

private def a_server_the_chat_goes_on_without(&url : -> String)
  it "answers without its tools and tells the model" do
    requests = ChatMCPUnreachableSpec.script
    chat = ChatMCPUnreachableSpec.chat
    chat.with_mcp(CrystalLLM.mcp(url: url.call, name: "linear"))

    chat.ask("Hi").content.should eq("Done")

    requests.first.tools.should be_empty
    note = ChatMCPUnreachableSpec.system_note(requests.first).not_nil!
    note.content.to_s.should contain("can't be reached")
    note.content.to_s.should contain("linear")
  end

  it "leaves the note out of the transcript" do
    ChatMCPUnreachableSpec.script
    chat = ChatMCPUnreachableSpec.chat
    chat.with_mcp(CrystalLLM.mcp(url: url.call, name: "linear")).ask("Hi")

    chat.messages.map(&.role).should eq(%w[user assistant])
  end

  it "logs a warning and emits one event" do
    ChatMCPUnreachableSpec.script
    instrumenter = CaptureInstrumenter.new
    address = url.call
    log = capture_log do
      CrystalLLM.config.instrumenter = instrumenter
      2.times { ChatMCPUnreachableSpec.chat.with_mcp(CrystalLLM.mcp(url: address, name: "linear")).ask("Hi") }
    end

    log.scan(/linear is unreachable/).size.should eq(1)
    events = instrumenter.events.select { |name, _| name == "mcp_unreachable.crystal_llm" }
    events.map { |_, payload| payload["server"] }.should eq(["linear"])
  end

  it "does not try again on the next turn, even from new objects" do
    ChatMCPUnreachableSpec.script
    address = url.call
    ChatMCPUnreachableSpec.chat.with_mcp(CrystalLLM.mcp(url: address, name: "linear")).ask("Hi")

    fresh = ChatMCPUnreachableSpec.chat
    fresh.with_mcp(CrystalLLM.mcp(url: address, name: "linear"))

    ChatMCPUnreachableSpec.elapsed { fresh.ask("Again") }.should be < 0.2
  end
end

private def a_failed_call_the_turn_goes_on_after(sits_out : Bool, &error : -> Exception)
  it "gives the model a tool error and finishes the turn" do
    server = ChatMCPUnreachableSpec::Files.new
    ChatMCPUnreachableSpec.failing_with(server, error.call).content.should eq("Done")

    ChatMCPUnreachableSpec.tool_result.to_s.should contain("files")
    ChatMCPUnreachableSpec.tool_result.to_s.should contain("failed")
  ensure
    server.try(&.close)
  end

  it(sits_out ? "sits the server out of the next request" : "keeps offering its tools") do
    server = ChatMCPUnreachableSpec::Files.new
    ChatMCPUnreachableSpec.failing_with(server, error.call)

    ChatSpec::Scripted.calls.last.tools.has_key?("echo").should eq(!sits_out)
    CrystalLLM::MCP::Outages.down?(server).should eq(sits_out)
  ensure
    server.try(&.close)
  end
end

describe CrystalLLM::Chat do
  before_each do
    CrystalLLM::MCP::Outages.clear
    ChatMCPUnreachableSpec.transport = ChatMCPUnreachableSpec::FailingTransport.new
  end

  after_each do
    ChatMCPUnreachableSpec.close_servers
    ChatMCPUnreachableSpec.transport.close
    CrystalLLM::MCP::Outages.clear
  end

  describe "when the connection is refused" do
    a_server_the_chat_goes_on_without { "http://127.0.0.1:#{ChatMCPUnreachableSpec.closed_port}/mcp" }
  end

  describe "when the server answers that it is unavailable" do
    a_server_the_chat_goes_on_without { ChatMCPUnreachableSpec.answering("503 Service Unavailable") }
  end

  describe "when the server answers with an internal error" do
    a_server_the_chat_goes_on_without do
      ChatMCPUnreachableSpec.answering("500 Internal Server Error", {} of String => String,
        %({"jsonrpc":"2.0","id":1,"error":{"code":-32603,"message":"boom"}}))
    end
  end

  describe "when the server limits the rate of requests" do
    a_server_the_chat_goes_on_without { ChatMCPUnreachableSpec.answering("429 Too Many Requests") }
  end

  describe "when the server's process exits" do
    it "answers without its tools and tells the model" do
      requests = ChatMCPUnreachableSpec.script
      chat = ChatMCPUnreachableSpec.chat
      chat.with_mcp(CrystalLLM.mcp(command: ["sh", "-c", "exit 1"], name: "files"))

      chat.ask("Hi").content.should eq("Done")

      requests.first.tools.should be_empty
      note = ChatMCPUnreachableSpec.system_note(requests.first).not_nil!
      note.content.to_s.should contain("can't be reached")
      note.content.to_s.should contain("files")
    end

    it "still raises from a direct call to the server" do
      server = CrystalLLM.mcp(command: ["sh", "-c", "exit 1"], name: "files")

      expect_raises(CrystalLLM::MCP::Error, /exited/) { server.tools }
    end
  end

  it "says the server is down when the tool choice names one of its tools" do
    requests = ChatMCPUnreachableSpec.script
    chat = ChatMCPUnreachableSpec.chat
    chat.with_mcp(CrystalLLM.mcp(url: ChatMCPUnreachableSpec.answering("503 Service Unavailable"), name: "linear"))
      .with_tool_options(choice: :search_issues)

    expect_raises(CrystalLLM::InvalidToolChoiceError, /search_issues.*can't be reached right now: linear\z/) do
      chat.ask("Find the bug")
    end
    requests.should be_empty
  end

  it "refuses a required tool call when the servers that are down leave no tools" do
    requests = ChatMCPUnreachableSpec.script
    chat = ChatMCPUnreachableSpec.chat
    chat.with_mcp(CrystalLLM.mcp(url: ChatMCPUnreachableSpec.answering("503 Service Unavailable"), name: "linear"))
      .with_tool_options(choice: :required)

    expect_raises(CrystalLLM::InvalidToolChoiceError, /required needs a tool.*can't be reached right now: linear\z/) do
      chat.ask("Find the bug")
    end
    expect_raises(CrystalLLM::InvalidToolChoiceError, /required/) { chat.render }
    requests.should be_empty
  end

  it "leaves a required tool call to the provider in a chat without MCP servers" do
    ChatMCPUnreachableSpec.script
    ChatMCPUnreachableSpec.chat.with_tool_options(choice: :required).ask("Hi").content.should eq("Done")
  end

  it "renders the request with the note about servers that are down" do
    ChatMCPUnreachableSpec.script
    chat = ChatMCPUnreachableSpec.chat
    chat.with_mcp(CrystalLLM.mcp(url: ChatMCPUnreachableSpec.answering("503 Service Unavailable"), name: "linear"))
      .add_message(role: :user, content: "Hi")

    rendered = chat.render.to_json
    rendered.should contain("can't be reached right now")
    rendered.should contain("linear")
  end

  it "refuses to render a tool choice of a server that is down" do
    ChatMCPUnreachableSpec.script
    chat = ChatMCPUnreachableSpec.chat
    chat.with_mcp(CrystalLLM.mcp(url: ChatMCPUnreachableSpec.answering("503 Service Unavailable"), name: "linear"))
      .with_tool_options(choice: :search_issues).add_message(role: :user, content: "Hi")

    expect_raises(CrystalLLM::InvalidToolChoiceError, /linear/) { chat.render }
  end

  it "keeps a test server answering after a request it cut off" do
    uri = URI.parse(ChatMCPUnreachableSpec.answering("503 Service Unavailable"))
    TCPSocket.open(uri.host.not_nil!, uri.port.not_nil!) { |socket| socket << "POST /mcp HTTP/1.1\r\n" }

    HTTP::Client.post(uri, body: "{}").status_code.should eq(503)
  end

  describe "Retry-After" do
    it "waits as long as a server that limits the rate asks, in seconds" do
      ChatMCPUnreachableSpec.down_after_backoff?("429 Too Many Requests", {"Retry-After" => "120"}).should be_true
    end

    it "waits until the date an unavailable server asks for" do
      retry_at = HTTP.format_time(Time.utc + 120.seconds)

      ChatMCPUnreachableSpec.down_after_backoff?("503 Service Unavailable", {"Retry-After" => retry_at}).should be_true
    end

    it "waits the usual backoff without one, or with one it cannot read" do
      passed = HTTP.format_time(Time.utc - 30.seconds)

      ChatMCPUnreachableSpec.down_after_backoff?("503 Service Unavailable").should be_false
      ChatMCPUnreachableSpec.down_after_backoff?("503 Service Unavailable", {"Retry-After" => "soon"}).should be_false
      ChatMCPUnreachableSpec.down_after_backoff?("503 Service Unavailable", {"Retry-After" => passed}).should be_false
    end
  end

  it "answers through the model while one server refuses the connection and another is unavailable" do
    reply = {id: "resp_1", object: "response", status: "completed", model: "gpt-5.4",
             output: [{type: "message", id: "msg_1", status: "completed", role: "assistant",
                       content: [{type: "output_text", text: "Hello", annotations: [] of String}]}],
             usage: {input_tokens: 5, output_tokens: 1, total_tokens: 6}}
    model = ChatMCPUnreachableSpec.answering("200 OK", {} of String => String, reply.to_json).sub(%r{/mcp\z}, "/v1")
    ChatSpec.configure
    CrystalLLM::Provider.register(:openai, CrystalLLM::Providers::OpenAI)
    context = CrystalLLM.context do |config|
      config.openai_api_key = "test-key"
      config.openai_api_base = model
    end
    refused = CrystalLLM.mcp(url: "http://127.0.0.1:#{ChatMCPUnreachableSpec.closed_port}/mcp", name: "refused")
    down = CrystalLLM.mcp(url: ChatMCPUnreachableSpec.answering("503 Service Unavailable"), name: "down")

    answer = context.chat(model: "gpt-5.4", provider: :openai, assume_model_exists: true).with_mcp(refused, down).ask("Hi")

    answer.content.should eq("Hello")
    (CrystalLLM::MCP::Outages.down?(refused) && CrystalLLM::MCP::Outages.down?(down)).should be_true
  end

  it "tries again after the backoff and offers the tools once the server is back" do
    requests = ChatMCPUnreachableSpec.script
    server = ChatMCPUnreachableSpec::RecoveringFixture.new
    chat = ChatMCPUnreachableSpec.chat
    chat.with_mcp(server)
    chat.ask("Hi")
    requests.last.tools.should be_empty
    CrystalLLM::MCP::Outages.pass((CrystalLLM::MCP::Outages::BACKOFF + 1).seconds)
    server.back = true

    chat.ask("Again")

    requests.last.tools.has_key?("echo").should be_true
    ChatMCPUnreachableSpec.system_note(requests.last).should be_nil
  ensure
    server.try(&.close)
  end

  it "keeps the tools a chat already listed when another chat finds the server down" do
    requests = ChatMCPUnreachableSpec.script
    server = ChatMCPUnreachableSpec::Fixture.new
    chat = ChatMCPUnreachableSpec.chat
    chat.with_mcp(server).ask("Hi")
    failing = ChatMCPUnreachableSpec::FailingFixture.new
    CrystalLLM::MCP::Outages.tools(failing).should be_empty

    chat.ask("Again")

    requests.last.tools.keys.should contain("echo")
  ensure
    server.try(&.close)
  end

  it "keeps servers apart when their settings depend on runtime state" do
    address = "http://127.0.0.1:#{ChatMCPUnreachableSpec.closed_port}/mcp"
    linear = CrystalLLM::MCP.define(url: -> { address }, name: "linear")
    down = linear.new
    other = linear.new
    CrystalLLM::MCP::Outages.tools(down)

    CrystalLLM::MCP::Outages.down?(down).should be_true
    CrystalLLM::MCP::Outages.down?(other).should be_false
  end

  describe "when one context cannot connect but others can" do
    server = nil.as(MCPStreams::Server?)

    before_each do
      server = MCPStreams::Server.new do |request, reply|
        case request.rpc_method
        when "server/discover"
          reply.json({result: {resultType: "complete", supportedVersions: ["2026-07-28"],
                               capabilities: {tools: {} of String => String}}})
        else
          sleep 1.2.seconds
          reply.json({result: {resultType: "complete", tools: [{name: "echo", inputSchema: {type: "object"}}]}})
        end
      end
    end

    after_each { server.try(&.close) }

    linear = -> { CrystalLLM::MCP.define(url: server.not_nil!.url, name: "linear") }
    dead_proxy = -> { "http://127.0.0.1:#{ChatMCPUnreachableSpec.closed_port}" }
    offered_after = ->(definition : CrystalLLM::MCP::Definition, failing : CrystalLLM::MCP) do
      CrystalLLM::MCP::Outages.tools(failing).should be_empty
      requests = ChatMCPUnreachableSpec.script
      ChatMCPUnreachableSpec.chat.with_mcp(definition.new).ask("Hi")
      requests.last.tools.keys
    end

    it "still offers the tools when that context goes through a proxy that is down" do
      definition = linear.call
      proxy = dead_proxy.call
      failing = definition.new(context: CrystalLLM.context { |config| config.http_proxy = proxy })

      offered_after.call(definition, failing).should eq(["echo"])
    end

    it "still offers the tools when that context gives up sooner" do
      definition = linear.call
      failing = definition.new(context: CrystalLLM.context { |config| config.request_timeout = 1 })

      offered_after.call(definition, failing).should eq(["echo"])
    end

    it "keeps other objects with the same connection settings waiting out the backoff" do
      definition = linear.call
      proxy = dead_proxy.call
      CrystalLLM::MCP::Outages.tools(definition.new(context: CrystalLLM.context { |config| config.http_proxy = proxy }))

      CrystalLLM::MCP::Outages.down?(definition.new(context: CrystalLLM.context { |config| config.http_proxy = proxy }))
        .should be_true
    end
  end

  it "keeps contexts with other TLS settings apart" do
    linear = CrystalLLM::MCP.define(url: "https://127.0.0.1:#{ChatMCPUnreachableSpec.closed_port}/mcp", name: "linear")
    unverified = CrystalLLM.context { |config| config.ssl = CrystalLLM::Transport::SSLOptions.new(verify: false) }
    CrystalLLM::MCP::Outages.tools(linear.new(context: unverified))

    CrystalLLM::MCP::Outages.down?(linear.new).should be_false
  end

  it "reports an outage once when chats find it at the same time" do
    server = CrystalLLM.mcp(url: "http://127.0.0.1:#{ChatMCPUnreachableSpec.closed_port}/mcp", name: "linear")
    done = Channel(Nil).new
    log = capture_log do
      2.times do
        spawn do
          CrystalLLM::MCP::Outages.tools(server)
          done.send(nil)
        end
      end
      2.times { done.receive }
    end

    log.scan(/unreachable/).size.should eq(1)
  end

  it "still raises from a direct call to the server" do
    server = CrystalLLM.mcp(url: "http://127.0.0.1:#{ChatMCPUnreachableSpec.closed_port}/mcp", name: "linear")

    expect_raises(CrystalLLM::ConnectionError) { server.tools }
  end

  it "still raises when the server answers that the credentials are missing" do
    ChatMCPUnreachableSpec.script
    chat = ChatMCPUnreachableSpec.chat
    chat.with_mcp(CrystalLLM.mcp(url: ChatMCPUnreachableSpec.answering("401 Unauthorized"), name: "linear"))

    expect_raises(CrystalLLM::UnauthorizedError) { chat.ask("Hi") }
  end

  it "still raises when the server does not know the endpoint" do
    ChatMCPUnreachableSpec.script
    chat = ChatMCPUnreachableSpec.chat
    chat.with_mcp(CrystalLLM.mcp(url: ChatMCPUnreachableSpec.answering("404 Not Found"), name: "linear"))

    expect_raises(CrystalLLM::MCP::Error, /HTTP 404/) { chat.ask("Hi") }
  end

  describe "a tool call the server fails" do
    describe "when it answers that it is unavailable" do
      a_failed_call_the_turn_goes_on_after(sits_out: true) { ChatMCPUnreachableSpec.unavailable(503).as(Exception) }
    end

    describe "when it limits the rate of requests" do
      a_failed_call_the_turn_goes_on_after(sits_out: true) { ChatMCPUnreachableSpec.unavailable(429).as(Exception) }
    end

    describe "when the connection drops or times out" do
      a_failed_call_the_turn_goes_on_after(sits_out: true) { CrystalLLM::ConnectionError.new("Read timed out").as(Exception) }
    end

    describe "when the server's process exits" do
      a_failed_call_the_turn_goes_on_after(sits_out: true) do
        CrystalLLM::MCP::Stdio::Unavailable.new("server exited").as(Exception)
      end
    end

    describe "when it answers with a JSON-RPC error" do
      a_failed_call_the_turn_goes_on_after(sits_out: false) do
        CrystalLLM::MCP::Error.new("Internal error", code: -32_603).as(Exception)
      end
    end

    it "still raises when the server refuses the credentials" do
      server = ChatMCPUnreachableSpec::Files.new
      expect_raises(CrystalLLM::UnauthorizedError) do
        ChatMCPUnreachableSpec.failing_with(server, CrystalLLM::UnauthorizedError.new("no"))
      end
    ensure
      server.try(&.close)
    end

    it "still raises when the server does not know the endpoint" do
      server = ChatMCPUnreachableSpec::Files.new
      expect_raises(CrystalLLM::MCP::Error, "HTTP 404") do
        ChatMCPUnreachableSpec.failing_with(server, ChatMCPUnreachableSpec.unavailable(404))
      end
    ensure
      server.try(&.close)
    end

    it "lets a handler the server declares answer instead" do
      server = ChatMCPUnreachableSpec::HandledFiles.new
      ChatMCPUnreachableSpec.failing_with(server, ChatMCPUnreachableSpec.unavailable(503))

      ChatMCPUnreachableSpec.tool_result.to_s.should contain("Handled HTTP 503")
      CrystalLLM::MCP::Outages.down?(server).should be_false
    ensure
      server.try(&.close)
    end

    it "gives the model a tool error when a call resumed with answers fails" do
      server = ChatMCPUnreachableSpec::Files.new
      ChatMCPUnreachableSpec.transport.error = ChatMCPUnreachableSpec.unavailable(503)
      tool = ChatMCPUnreachableSpec.echo(server)

      result = tool.resume_call({"requests" => JSON::Any.new([] of JSON::Any)}, {"text" => JSON::Any.new("hi")},
        tool_call: nil)

      result.as(JSON::Any)["error"].as_s.should match(/files MCP server failed/)
    ensure
      server.try(&.close)
    end

    it "still raises when checking on a task fails" do
      server = ChatMCPUnreachableSpec::Files.new
      ChatMCPUnreachableSpec.transport.error = ChatMCPUnreachableSpec.unavailable(503)
      tool = ChatMCPUnreachableSpec.echo(server)

      expect_raises(CrystalLLM::MCP::Error) do
        tool.resume_call({"task" => JSON.parse(%({"taskId": "t1", "status": "working"}))}, {} of String => JSON::Any, tool_call: nil)
      end
    ensure
      server.try(&.close)
    end

    it "skips the call while the server sits out, for its tools registered with with_tools" do
      server = ChatMCPUnreachableSpec::Files.new
      tool = ChatMCPUnreachableSpec.echo(server)
      ChatMCPUnreachableSpec.transport.error = ChatMCPUnreachableSpec.unavailable(503)
      tool.call({"text" => JSON::Any.new("hi")})

      tool.call({"text" => JSON::Any.new("again")}).as(JSON::Any)["error"].as_s.should match(/files/)
      ChatMCPUnreachableSpec.transport.failures.should eq(1)
    ensure
      server.try(&.close)
    end

    it "raises what its own fixed arguments raise, without sitting the server out" do
      server = ChatMCPUnreachableSpec::FixedFiles.new
      tool = ChatMCPUnreachableSpec.echo(server)

      expect_raises(CrystalLLM::ConnectionError, "database down") { tool.call({} of String => JSON::Any) }
      server.tools_listed?.should be_true
    ensure
      server.try(&.close)
    end

    it "raises what its wrap method raises, without sitting the server out" do
      server = ChatMCPUnreachableSpec::WrappedFiles.new
      tool = ChatMCPUnreachableSpec.echo(server)

      expect_raises(CrystalLLM::ConnectionError, "cache down") { tool.call({"text" => JSON::Any.new("hi")}) }
      server.tools_listed?.should be_true
    ensure
      server.try(&.close)
    end

    it "still raises from a direct call to the server" do
      server = ChatMCPUnreachableSpec::Files.new
      server.tools
      ChatMCPUnreachableSpec.transport.error = ChatMCPUnreachableSpec.unavailable(503)

      expect_raises(CrystalLLM::MCP::Error, "HTTP 503") { server.call(:echo, text: "hi") }
    ensure
      server.try(&.close)
    end
  end

  it "still raises when the server refuses the credentials" do
    ChatMCPUnreachableSpec.script
    server = CrystalLLM.mcp(transport: ChatMCPUnreachableSpec::Refusing.new, name: "linear")
    chat = ChatMCPUnreachableSpec.chat.with_mcp(server)

    expect_raises(CrystalLLM::UnauthorizedError) { chat.ask("Hi") }
  end
end
