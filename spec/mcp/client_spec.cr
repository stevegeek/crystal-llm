# ported from spec/ruby_llm/mcp/client_spec.rb @ ruby_llm 2.2.3
require "../spec_helper"
require "../support/mcp_helpers"

module ClientSpec
  alias Message = CrystalLLM::MCP::Transport::Message

  def self.any(value) : JSON::Any
    JSON.parse(value.to_json)
  end

  def self.hash(value) : Message
    any(value).as_h
  end

  # A transport that answers list requests with one tool per page and the
  # next of *cursors*.
  class PagedTransport < CrystalLLM::MCP::Transport
    getter requests = [] of Message

    def initialize(@cursors : Array(JSON::Any))
    end

    def request(message : Message, *, version : String?, timeout : Float64?,
                headers : Hash(String, String), &_on_notification : Message ->) : Message
      @requests << message
      if message["method"] == "server/discover"
        return ClientSpec.hash({result: {supportedVersions: ["2026-07-28"]}})
      end

      cursor = @cursors.shift? || JSON::Any.new(nil)
      {"result" => JSON::Any.new({"tools" => ClientSpec.any(["search"]), "nextCursor" => cursor})}
    end

    def notify(message : Message, *, version : String?) : Nil
    end

    def cancel(notification : Message, *, version : String?) : Nil
    end

    def close : Nil
    end

    def sent_cursors : Array(JSON::Any?)
      requests.map { |message| message["params"]?.try(&.as_h?).try(&.["cursor"]?) }
    end
  end

  def self.paged_transport(*cursors) : PagedTransport
    PagedTransport.new(cursors.to_a.map { |cursor| JSON::Any.new(cursor) })
  end

  # A transport that answers each request with what its block returns for
  # the method and the number of times the method was sent.
  class FakeServer < CrystalLLM::MCP::Transport
    getter sent = [] of String
    getter params = {} of String => JSON::Any
    getter? closed = false

    def initialize(&@answer : String, Int32 -> Message)
    end

    def request(message : Message, *, version : String?, timeout : Float64?,
                headers : Hash(String, String), &_on_notification : Message ->) : Message
      method = message["method"].as_s
      @sent << method
      @params[method] = message["params"]
      reply = @answer.call(method, @sent.count(method))
      {"jsonrpc" => JSON::Any.new("2.0"), "id" => message["id"]}.merge(reply)
    end

    def notify(message : Message, *, version : String?) : Nil
      @sent << message["method"].as_s
    end

    def cancel(notification : Message, *, version : String?) : Nil
    end

    def close : Nil
      @closed = true
    end
  end

  def self.unsupported(*versions) : Message
    hash({error: {code: -32_022, message: "Unsupported protocol version",
                  data: {supported: versions.to_a, requested: "2026-07-28"}}})
  end

  def self.handshake(version : String) : Message
    hash({result: {protocolVersion: version, capabilities: {} of String => String}})
  end

  def self.legacy(version : String) : FakeServer
    FakeServer.new do |method|
      method == "initialize" ? handshake(version) : hash({error: {code: -32_601, message: "Not found"}})
    end
  end

  # A transport whose sessions a spec ends, and whose requests it can hold
  # until it releases them, as upstream's ending server does with threads.
  class EndingServer < CrystalLLM::MCP::Transport
    getter sent = Channel(String).new(1_000)

    def initialize
      @session = 0
      @session_id = nil.as(String?)
      @ended = [] of String
      @pauses = 0
      @holds = 0
      @held = Channel(Nil).new(100)
      @released = Channel(Nil).new(100)
      @closed = false
    end

    def end_session : Nil
      @session_id.try { |id| @ended << id }
    end

    def pause(count : Int32) : Nil
      @pauses += count
    end

    def hold(count : Int32) : Nil
      @holds += count
    end

    def held : Nil
      select
      when @held.receive
      when timeout(5.seconds)
        raise "nothing was held"
      end
    end

    def release : Nil
      @released.send(nil)
    end

    def request(message : Message, *, version : String?, timeout : Float64?,
                headers : Hash(String, String), &_on_notification : Message ->) : Message
      method = message["method"].as_s
      @sent.send(method)
      case method
      when "server/discover"
        {"id" => message["id"], "error" => ClientSpec.any({code: -32_601, message: "Not found"})}
      when "initialize" then start_session(message)
      else
        wait if take_pause?
        {"id" => message["id"], "result" => JSON::Any.new({"session" => JSON::Any.new(current_session.to_i64)})}
      end
    end

    def listen(message : Message?, *, version : String?, &_on_message : Message ->) : Message?
      hold(1)
      current_session
      nil
    end

    def notify(message : Message, *, version : String?) : Nil
      @sent.send(message["method"].as_s)
    end

    def cancel(notification : Message, *, version : String?) : Nil
    end

    def close : Nil
      @closed = true
    end

    def session : CrystalLLM::MCP::Transport::Session
      @closed ? nil : @session_id
    end

    private def start_session(message : Message) : Message
      @closed = false
      @session += 1
      @session_id = @session.to_s
      {"id" => message["id"], "result" => ClientSpec.any({protocolVersion: "2025-06-18", capabilities: {} of String => String})}
    end

    private def current_session : Int32
      session = @session
      id = @session_id
      wait if take_hold?
      if id && @ended.includes?(id)
        raise CrystalLLM::MCP::SessionExpired.new("ended", session: id)
      end

      session
    end

    # Takes one of the pauses or holds, when there is one, as upstream pops
    # its queues without waiting.
    private def take_pause? : Bool
      return false unless @pauses > 0

      @pauses -= 1
      true
    end

    private def take_hold? : Bool
      return false unless @holds > 0

      @holds -= 1
      true
    end

    # Waits to be released.
    private def wait : Nil
      @held.send(nil)
      @released.receive
    end
  end

  # Runs the block in a fiber and returns a channel with its value or the
  # exception it raised.
  def self.fiber(&block : -> Message?) : Channel(Message? | Exception)
    channel = Channel(Message? | Exception).new(1)
    spawn do
      channel.send(block.call)
    rescue error
      channel.send(error)
    end
    channel
  end

  def self.finish(channel : Channel(Message? | Exception)) : Message?
    value = select
    when result = channel.receive then result
    when timeout(5.seconds) then raise "fiber did not finish"
    end
    raise value if value.is_a?(Exception)

    value
  end
end

describe CrystalLLM::MCP::Client do
  describe "with a 2026-07-28 server" do
    it "discovers the server" do
      client = CrystalLLM::MCP::Client.new(MCPSpec.stdio)
      client.server["instructions"].should eq("A server for specs.")
      client.modern?.should be_true
    ensure
      client.try(&.close)
    end

    it "sends the protocol version, client info, and capabilities with every request" do
      client = CrystalLLM::MCP::Client.new(MCPSpec.stdio)
      meta = client.request("meta/echo")["meta"].as_h

      meta["io.modelcontextprotocol/protocolVersion"].should eq("2026-07-28")
      meta["io.modelcontextprotocol/clientInfo"].should eq(ClientSpec.any({name: "crystal_llm", version: CrystalLLM::VERSION}))
      meta["io.modelcontextprotocol/clientCapabilities"].should eq(ClientSpec.any({} of String => String))
    ensure
      client.try(&.close)
    end

    it "reads the meta it sends, for requests an application sends itself" do
      client = CrystalLLM::MCP::Client.new(MCPSpec.stdio)
      sent = client.request("meta/echo")["meta"].as_h
      capabilities = ClientSpec.hash({extensions: {"io.example/x" => {} of String => String}})
      meta = CrystalLLM::MCP::Client.new(nil, capabilities: capabilities).meta

      JSON.parse(client.meta.to_json).as_h.should eq(sent.select(client.meta.keys))
      meta["io.modelcontextprotocol/clientCapabilities"].should eq(JSON::Any.new(capabilities))
    ensure
      client.try(&.close)
    end

    it "follows pagination cursors" do
      client = CrystalLLM::MCP::Client.new(MCPSpec.stdio)
      names = client.list("tools/list", "tools").map(&.["name"].as_s)

      names.should eq(%w[echo add fail picture slow wait deploy connect delete_everything])
    ensure
      client.try(&.close)
    end

    [nil, false].each do |cursor|
      it "stops at a cursor of #{cursor.inspect}" do
        transport = ClientSpec.paged_transport(cursor, "unreachable")

        CrystalLLM::MCP::Client.new(transport).list("tools/list", "tools").should eq([JSON::Any.new("search")])
      end
    end

    it "follows an empty cursor" do
      transport = ClientSpec.paged_transport("", nil)

      CrystalLLM::MCP::Client.new(transport).list("tools/list", "tools").map(&.as_s).should eq(%w[search search])
      transport.sent_cursors.last.should eq(JSON::Any.new(""))
    end

    # Upstream lowers PAGE_LIMIT to 2 with stub_const; the repeated cursor is
    # followed all the same under the real limit.
    it "follows a repeated cursor to the last page" do
      transport = ClientSpec.paged_transport("same", "same", nil)

      CrystalLLM::MCP::Client.new(transport).list("tools/list", "tools").map(&.as_s).should eq(%w[search search search])
    end

    # Upstream lowers PAGE_LIMIT to 2 with stub_const; this server pages past
    # the real limit instead.
    it "raises when a list does not end" do
      limit = CrystalLLM::MCP::Client::PAGE_LIMIT
      transport = ClientSpec::PagedTransport.new(Array.new(limit + 2) { JSON::Any.new("same") })

      expect_raises(CrystalLLM::MCP::Error, "The server did not finish tools/list in #{limit} pages") do
        CrystalLLM::MCP::Client.new(transport).list("tools/list", "tools")
      end
      transport.sent_cursors.count(JSON::Any.new("same")).should eq(limit)
    end

    it "times out on a server that stops in the middle of a line" do
      stalled = CrystalLLM::MCP::Client.new(CrystalLLM::MCP::Stdio.new(MCPSpec.command, timeout: 1.0))

      expect_raises(CrystalLLM::MCP::Error, /did not answer in time/) { stalled.request("spec/stall") }
    ensure
      stalled.try(&.close)
    end

    it "raises JSON-RPC errors with their code" do
      client = CrystalLLM::MCP::Client.new(MCPSpec.stdio)
      error = expect_raises(CrystalLLM::MCP::Error, "Method not found") { client.request("unknown/method") }
      error.code.should eq(-32_601)
    ensure
      client.try(&.close)
    end
  end

  describe "with a server that predates 2026-07-28" do
    env = {"MCP_ERA" => "legacy"}

    it "falls back to the initialize handshake" do
      client = CrystalLLM::MCP::Client.new(MCPSpec.stdio(env))
      client.server["serverInfo"].should eq(ClientSpec.any({name: "spec-server", version: "0.9.0"}))
      client.version.should eq("2025-06-18")
      client.modern?.should be_false
    ensure
      client.try(&.close)
    end

    it "works after the handshake" do
      client = CrystalLLM::MCP::Client.new(MCPSpec.stdio(env))
      client.list("tools/list", "tools").size.should eq(9)
    ensure
      client.try(&.close)
    end

    it "shakes hands again after closing" do
      client = CrystalLLM::MCP::Client.new(MCPSpec.stdio(env))
      client.list("tools/list", "tools")
      client.close

      client.list("tools/list", "tools").size.should eq(9)
    ensure
      client.try(&.close)
    end

    it "reports a change once the request that carried it is answered, so the report can make requests" do
      sizes = [] of Int32
      changing = nil.as(CrystalLLM::MCP::Client?)
      changing = CrystalLLM::MCP::Client.new(MCPSpec.stdio(env)) do
        sizes << changing.not_nil!.list("tools/list", "tools").size
      end

      changing.not_nil!.request("spec/change_tools")

      sizes.should eq([10])
    ensure
      changing.try(&.close)
    end
  end

  describe "protocol versions" do
    it "sends a request again when the server rejects a version it lists" do
      server = ClientSpec::FakeServer.new do |method, attempt|
        next ClientSpec.unsupported("2026-07-28") if method == "server/discover" && attempt == 1

        ClientSpec.hash({result: {supportedVersions: ["2026-07-28"]}})
      end
      mcp_client = CrystalLLM::MCP::Client.new(server)

      mcp_client.server.should eq(ClientSpec.hash({supportedVersions: ["2026-07-28"]}))
      mcp_client.modern?.should be_true
      server.sent.should eq(["server/discover", "server/discover"])
    end

    it "sends a request again only once" do
      server = ClientSpec::FakeServer.new { ClientSpec.unsupported("2026-07-28") }

      expect_raises(CrystalLLM::MCP::Error, "Unsupported protocol version") do
        CrystalLLM::MCP::Client.new(server).server
      end
      server.sent.should eq(["server/discover", "server/discover"])
    end

    it "shakes hands with a server that rejects the revision without listing any" do
      server = ClientSpec::FakeServer.new do |method|
        if method == "initialize"
          ClientSpec.handshake("2025-06-18")
        else
          ClientSpec.hash({error: {code: -32_022, message: "Unsupported protocol version"}})
        end
      end
      mcp_client = CrystalLLM::MCP::Client.new(server)

      mcp_client.server

      mcp_client.version.should eq("2025-06-18")
      server.sent.should eq(["server/discover", "initialize", "notifications/initialized"])
    end

    it "shakes hands with a server that rejects the revision while listing an older one" do
      server = ClientSpec::FakeServer.new do |method|
        method == "initialize" ? ClientSpec.handshake("2025-11-25") : ClientSpec.unsupported("2025-11-25", "2025-06-18")
      end
      mcp_client = CrystalLLM::MCP::Client.new(server)

      mcp_client.server

      mcp_client.version.should eq("2025-11-25")
      server.sent.should eq(["server/discover", "initialize", "notifications/initialized"])
    end

    it "does not shake hands with a server that lists no version it speaks" do
      server = ClientSpec::FakeServer.new { ClientSpec.unsupported("2027-01-01") }

      expect_raises(CrystalLLM::MCP::Error, "Unsupported protocol version") do
        CrystalLLM::MCP::Client.new(server).server
      end
      server.sent.should_not contain("initialize")
    end

    it "speaks every version it knows from before 2026-07-28" do
      CrystalLLM::MCP::Client::LEGACY_VERSIONS.each do |version|
        mcp_client = CrystalLLM::MCP::Client.new(ClientSpec.legacy(version))

        mcp_client.server

        mcp_client.version.should eq(version)
      end
    end

    it "declares only its extensions in the handshake" do
      server = ClientSpec.legacy("2025-06-18")
      capabilities = ClientSpec.hash({elicitation: {form: {} of String => String},
                                      extensions:  {"com.example/audit" => {} of String => String}})

      CrystalLLM::MCP::Client.new(server, capabilities: capabilities).server

      server.params["initialize"]["capabilities"].should eq(ClientSpec.any({extensions: {"com.example/audit" => {} of String => String}}))
    end

    it "disconnects from a server that answers the handshake with a version it does not speak" do
      server = ClientSpec.legacy("2099-01-01")
      mcp_client = CrystalLLM::MCP::Client.new(server)

      expect_raises(CrystalLLM::MCP::Error, /protocol version 2099-01-01/) { mcp_client.server }
      mcp_client.version.should be_nil
      server.closed?.should be_true
      server.sent.should_not contain("notifications/initialized")
    end
  end

  describe "with a server that answers discovery without 2026-07-28" do
    it "falls back to the initialize handshake" do
      client = CrystalLLM::MCP::Client.new(MCPSpec.stdio({"MCP_ERA" => "discover_without_modern"}))
      client.list("tools/list", "tools").size.should eq(9)
      client.version.should eq("2025-06-18")
    ensure
      client.try(&.close)
    end
  end

  describe "sessions that end" do
    session = ->(number : Int32) { {"session" => JSON::Any.new(number.to_i64)} }

    sent_since_last_check = ->(server : ClientSpec::EndingServer) do
      methods = [] of String
      loop do
        select
        when method = server.sent.receive then methods << method
        else
          break
        end
      end
      methods
    end

    connected = ->(server : ClientSpec::EndingServer) do
      CrystalLLM::MCP::Client.new(server).tap(&.server)
    end

    it "starts a new session when a request finds the old one ended" do
      server = ClientSpec::EndingServer.new
      mcp_client = connected.call(server)
      server.end_session

      mcp_client.request("tools/list").should eq(session.call(2))
    end

    it "starts a new session when the client closes while a request finds the old one ended" do
      server = ClientSpec::EndingServer.new
      mcp_client = connected.call(server)
      server.end_session
      server.hold(1)

      request = ClientSpec.fiber { mcp_client.request("tools/list") }
      server.held
      mcp_client.close
      server.release

      ClientSpec.finish(request).should eq(session.call(2))
    end

    it "starts one new session when requests on two fibers find the old one ended" do
      server = ClientSpec::EndingServer.new
      mcp_client = connected.call(server)
      sent_since_last_check.call(server)
      server.end_session
      server.hold(2)

      requests = Array.new(2) { ClientSpec.fiber { mcp_client.request("tools/list") } }
      2.times { server.held }
      2.times { server.release }

      requests.map { |request| ClientSpec.finish(request) }.should eq([session.call(2), session.call(2)])
      sent_since_last_check.call(server).count("initialize").should eq(1)
    end

    it "starts a new session when a request is sent on a session another fiber started and that one ends" do
      server = ClientSpec::EndingServer.new
      mcp_client = connected.call(server)
      server.end_session
      server.pause(1)

      request = ClientSpec.fiber { mcp_client.request("tools/list") }
      server.held
      mcp_client.request("tools/list").should eq(session.call(2))
      server.end_session
      server.release

      ClientSpec.finish(request).should eq(session.call(3))
    end

    it "keeps the new session a request started while a listener waited on the old one" do
      server = ClientSpec::EndingServer.new
      mcp_client = CrystalLLM::MCP::Client.new(server)
      listener = ClientSpec.fiber { mcp_client.listen({} of String => JSON::Any) { nil } }
      server.held
      sent_since_last_check.call(server)
      server.end_session
      mcp_client.request("tools/list").should eq(session.call(2))
      server.release

      expect_raises(CrystalLLM::MCP::SessionExpired) { ClientSpec.finish(listener) }
      sent_since_last_check.call(server).count("initialize").should eq(1)
      mcp_client.request("tools/list").should eq(session.call(2))
    end

    it "starts a new session when the session a listener recovered ends too" do
      server = ClientSpec::EndingServer.new
      mcp_client = connected.call(server)
      server.end_session
      listener = ClientSpec.fiber { mcp_client.listen({} of String => JSON::Any) { nil } }
      server.held
      sent_since_last_check.call(server)
      server.end_session
      server.release

      expect_raises(CrystalLLM::MCP::SessionExpired) { ClientSpec.finish(listener) }
      sent_since_last_check.call(server).count("initialize").should eq(1)
      mcp_client.request("tools/list").should eq(session.call(3))
    end
  end
end
