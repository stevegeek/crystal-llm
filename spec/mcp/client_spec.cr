# ported from spec/ruby_llm/mcp/client_spec.rb @ ruby_llm 2.3.0
#
# A callback that leaves a subscription raises `ClientSpec::Leave` where
# ruby_llm's breaks out of the block or a deadline fires in it, since a
# captured block has no `break`.
require "../spec_helper"
require "../support/mcp_helpers"
require "../support/mcp_internals"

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
    getter calls = [] of {String, Message}
    getter? closed = false

    # What a stream of the server's session, or a subscription, plays out
    # with a way to send the client a notification.
    property stream : Proc(Proc(Message, Nil), Nil)? = nil

    # What runs instead of taking the initialized notification.
    property notified : Proc(Nil)? = nil

    # What runs as the client cancels a request.
    property cancelling : Proc(Nil)? = nil
    getter cancelled = [] of String

    def initialize(&@answer : String, Int32 -> Message)
    end

    def request(message : Message, *, version : String?, timeout : Float64?,
                headers : Hash(String, String), &_on_notification : Message ->) : Message
      method = message["method"].as_s
      @sent << method
      @params[method] = message["params"]
      @calls << {method, message["params"].as_h}
      reply = @answer.call(method, @sent.count(method))
      {"jsonrpc" => JSON::Any.new("2.0"), "id" => message["id"]}.merge(reply)
    end

    def listen(message : Message?, *, version : String?, &on_message : Message ->) : Message?
      @stream.try(&.call(on_message))
      nil
    end

    def notify(message : Message, *, version : String?) : Nil
      @sent << message["method"].as_s
      @notified.try(&.call)
    end

    def cancel(notification : Message, *, version : String?) : Nil
      @cancelled << notification["method"].as_s
      @cancelling.try(&.call)
    end

    def close : Nil
      CrystalLLM::Support::Cancellation.check
      @closed = true
    end

    # The resources the client unsubscribed from.
    def unsubscribed : Array(String)
      calls.compact_map { |(method, params)| params["uri"].as_s if method == "resources/unsubscribe" }
    end
  end

  class Leave < Exception
  end

  UPDATED = hash({method: "notifications/resources/updated", params: {uri: "file:///a"}})

  def self.refusal(message : String, code : Int32 = -32_603) : Message
    hash({error: {code: code, message: message}})
  end

  # A server that predates subscriptions, which answers with what *special*
  # returns, if anything, and whose session streams *stream*.
  def self.session_server(stream : Proc(Proc(Message, Nil), Nil) = quiet_stream,
                          &special : String, Int32 -> Message?) : FakeServer
    server = FakeServer.new do |method, attempt|
      special.call(method, attempt) || case method
      when "initialize"      then handshake("2025-06-18")
      when "server/discover" then refusal("Not found", -32_601)
      else                        hash({result: {} of String => String})
      end
    end
    server.stream = stream
    server
  end

  def self.session_server(stream : Proc(Proc(Message, Nil), Nil) = quiet_stream) : FakeServer
    session_server(stream) { nil }
  end

  def self.quiet_stream : Proc(Proc(Message, Nil), Nil)
    Proc(Proc(Message, Nil), Nil).new { |_notify| nil }
  end

  def self.updating : Proc(Proc(Message, Nil), Nil)
    Proc(Proc(Message, Nil), Nil).new { |notify| notify.call(UPDATED) }
  end

  def self.raising(error : Exception) : Proc(Proc(Message, Nil), Nil)
    Proc(Proc(Message, Nil), Nil).new { |_notify| raise error }
  end

  def self.watching(*uris : String) : Message
    {"resourceSubscriptions" => any(uris.to_a)}
  end

  # Listens until the resource changes.
  def self.abandon(client : CrystalLLM::MCP::Client, *uris : String) : Nil
    expect_raises(Leave) do
      client.listen(watching(*uris)) { |notification| raise Leave.new if notification == UPDATED }
    end
  end

  # A server on the 2026-07-28 revision whose subscription plays out *stream*.
  def self.subscribing(stream : Proc(Proc(Message, Nil), Nil)) : FakeServer
    server = FakeServer.new do |method|
      hash({result: method == "server/discover" ? {"supportedVersions" => ["2026-07-28"]} : {} of String => Array(String)})
    end
    server.stream = stream
    server
  end

  # Announces a change with each handshake, which it fails while told to.
  class AnnouncingServer < FakeServer
    property? failing = false
    property session : CrystalLLM::MCP::Transport::Session = nil

    def initialize
      super do |method, _attempt|
        case method
        when "server/discover" then ClientSpec.refusal("Not found", -32_601)
        when "initialize"      then ClientSpec.handshake("2025-06-18")
        else                        ClientSpec.hash({result: {tools: [] of String}})
        end
      end
    end

    def request(message : Message, *, version : String?, timeout : Float64?,
                headers : Hash(String, String), &on_notification : Message ->) : Message
      if message["method"] == "initialize"
        changed = failing? ? "resources" : "tools"
        on_notification.call(ClientSpec.hash({method: "notifications/#{changed}/list_changed"}))
        return ClientSpec.refusal("Initialization failed") if failing?
      end

      super(message, version: version, timeout: timeout, headers: headers, &on_notification)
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

    # Holds the handshake until a ping finds its session ended.
    property? holding_handshake = false
    @expired = Channel(Nil).new(10)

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
      when "initialize"
        if holding_handshake?
          release
          @expired.receive
          # Lets the listener that found it wait for this handshake.
          sleep 0.05.seconds
        end
        start_session(message)
      else
        wait if take_pause?
        {"id" => message["id"], "result" => JSON::Any.new({"session" => JSON::Any.new(current_session.to_i64)})}
      end
    end

    def listen(message : Message?, *, version : String?, &_on_message : Message ->) : Message?
      unless holding_handshake?
        hold(1)
        current_session
      end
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
        @expired.send(nil) if holding_handshake?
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
      select
      when @released.receive
      when timeout(5.seconds)
        raise "the request was not released"
      end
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

  describe "a change announced while the client connects" do
    connecting = -> do
      server = ClientSpec::AnnouncingServer.new
      changes = [] of String
      mcp_client = nil.as(CrystalLLM::MCP::Client?)
      mcp_client = CrystalLLM::MCP::Client.new(server) do |change|
        mcp_client.not_nil!.list("tools/list", "tools")
        changes << change["method"].as_s
      end
      {server, mcp_client.not_nil!, changes}
    end

    it "reaches a report that makes requests" do
      _server, mcp_client, changes = connecting.call

      mcp_client.list("tools/list", "tools").should be_empty
      changes.should eq(["notifications/tools/list_changed"])
    end

    it "discards changes from a failed initialize even when the next connection succeeds" do
      server, mcp_client, changes = connecting.call
      server.failing = true
      expect_raises(CrystalLLM::MCP::Error, "Initialization failed") { mcp_client.server }
      changes.should be_empty

      server.failing = false
      mcp_client.server
      changes.should eq(["notifications/tools/list_changed"])
    end

    it "connects without a change callback" do
      CrystalLLM::MCP::Client.new(ClientSpec::AnnouncingServer.new).server["protocolVersion"].should eq("2025-06-18")
    end

    it "reaches one again after a new session" do
      server, mcp_client, changes = connecting.call
      mcp_client.server
      server.session = "session-1"
      mcp_client.spec_reconnect(server.session, nil)

      changes.size.should eq(2)
    end
  end

  describe "the resources of a session" do
    it "keeps the ones whose stream ends, to listen again" do
      server = ClientSpec.session_server

      CrystalLLM::MCP::Client.new(server).listen(ClientSpec.watching("file:///a")) { nil }

      server.unsubscribed.should be_empty
    end

    it "unsubscribes from the ones it no longer listens to" do
      server = ClientSpec.session_server
      mcp_client = CrystalLLM::MCP::Client.new(server)

      mcp_client.listen(ClientSpec.watching("file:///a")) { nil }
      mcp_client.listen(ClientSpec.watching("file:///b")) { nil }

      server.unsubscribed.should eq(["file:///a"])
    end

    it "unsubscribes from the ones the listener abandons" do
      server = ClientSpec.session_server(ClientSpec.updating)

      ClientSpec.abandon(CrystalLLM::MCP::Client.new(server), "file:///a")

      server.sent.last.should eq("resources/unsubscribe")
      server.unsubscribed.should eq(["file:///a"])
    end

    {"whose listener is cancelled"  => CrystalLLM::CancelledError.new,
     "whose caller gave up waiting" => ClientSpec::Leave.new}.each do |name, error|
      it "unsubscribes from the ones #{name}" do
        server = ClientSpec.session_server(ClientSpec.raising(error))

        expect_raises(Exception) do
          CrystalLLM::MCP::Client.new(server).listen(ClientSpec.watching("file:///a")) { nil }
        end.should be(error)

        server.sent.last.should eq("resources/unsubscribe")
      end
    end

    it "keeps the ones whose connection failed, to listen again" do
      server = ClientSpec.session_server(ClientSpec.raising(CrystalLLM::ConnectionError.new("Gone")))

      expect_raises(CrystalLLM::ConnectionError) do
        CrystalLLM::MCP::Client.new(server).listen(ClientSpec.watching("file:///a")) { nil }
      end

      server.unsubscribed.should be_empty
    end

    it "abandons a session even when the server will not unsubscribe" do
      server = ClientSpec.session_server(ClientSpec.updating) do |method, _attempt|
        ClientSpec.refusal("Gone") if method == "resources/unsubscribe"
      end

      log = capture_log do
        ClientSpec.abandon(CrystalLLM::MCP::Client.new(server), "file:///a")
      end
      log.should contain("Could not unsubscribe from resources: Gone")
    end

    it "unsubscribes from the ones it subscribed to before a listener is cancelled" do
      server = ClientSpec.session_server do |method, attempt|
        raise CrystalLLM::CancelledError.new if method == "resources/subscribe" && attempt == 2
      end

      expect_raises(CrystalLLM::CancelledError) do
        CrystalLLM::MCP::Client.new(server).listen(ClientSpec.watching("file:///a", "file:///b")) { nil }
      end

      server.unsubscribed.should contain("file:///a")
    end

    it "unsubscribes from the ones it subscribed to when another subscription fails" do
      server = ClientSpec.session_server do |method, attempt|
        ClientSpec.refusal("Unknown resource", -32_602) if method == "resources/subscribe" && attempt == 2
      end

      expect_raises(CrystalLLM::MCP::Error, /Unknown resource/) do
        CrystalLLM::MCP::Client.new(server).listen(ClientSpec.watching("file:///a", "file:///b")) { nil }
      end

      server.unsubscribed.should contain("file:///a")
    end

    it "unsubscribes from the ones of a session abandoned as it is acknowledged" do
      server = ClientSpec.session_server

      expect_raises(ClientSpec::Leave) do
        CrystalLLM::MCP::Client.new(server).listen(ClientSpec.watching("file:///a")) { raise ClientSpec::Leave.new }
      end

      server.unsubscribed.should contain("file:///a")
    end

    it "unsubscribes from every one of a session abandoned by a cancelled chat" do
      server = ClientSpec.session_server(ClientSpec.raising(CrystalLLM::CancelledError.new)) do |method, _attempt|
        CrystalLLM::Support::Cancellation.check if method == "resources/unsubscribe"
        nil
      end
      cancelled = Proc(Nil).new { raise CrystalLLM::CancelledError.new }

      expect_raises(CrystalLLM::CancelledError) do
        CrystalLLM::Support::Cancellation.watch(cancelled) do
          CrystalLLM::MCP::Client.new(server).listen(ClientSpec.watching("file:///a", "file:///b")) { nil }
        end
      end

      server.unsubscribed.should eq(%w[file:///a file:///b])
    end

    it "forgets the ones of a session that expired while unsubscribing" do
      server = ClientSpec.session_server(ClientSpec.updating) do |method, attempt|
        next unless method == "resources/unsubscribe"
        raise CrystalLLM::MCP::SessionExpired.new("ended") if attempt == 1

        ClientSpec.refusal("Gone")
      end
      mcp_client = CrystalLLM::MCP::Client.new(server)

      ClientSpec.abandon(mcp_client, "file:///a")
      mcp_client.listen(ClientSpec.watching("file:///b")) { nil }

      server.sent.count("resources/unsubscribe").should eq(2)
    end

    it "unsubscribes from every one when the server will not unsubscribe from one" do
      server = ClientSpec.session_server(ClientSpec.updating) do |method, attempt|
        ClientSpec.refusal("Gone") if method == "resources/unsubscribe" && attempt == 1
      end

      ClientSpec.abandon(CrystalLLM::MCP::Client.new(server), "file:///a", "file:///b")

      server.unsubscribed.should eq(%w[file:///a file:///b])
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

    it "closes a custom transport when its initialized notification fails" do
      server = ClientSpec.legacy("2025-06-18")
      server.notified = -> { raise CrystalLLM::MCP::Error.new("unavailable") }
      mcp_client = CrystalLLM::MCP::Client.new(server)

      expect_raises(CrystalLLM::MCP::Error, "unavailable") { mcp_client.server }
      mcp_client.version.should be_nil
      server.closed?.should be_true
    end

    it "forgets an expired custom session even if its replacement fails" do
      server = ClientSpec::FakeServer.new do |method, attempt|
        next ClientSpec.unsupported("2025-06-18") if method == "server/discover"
        raise CrystalLLM::MCP::SessionExpired.new("gone") unless method == "initialize"
        raise CrystalLLM::MCP::Error.new("unavailable") if attempt == 2

        ClientSpec.handshake("2025-06-18")
      end
      mcp_client = CrystalLLM::MCP::Client.new(server)
      expect_raises(CrystalLLM::MCP::Error, "unavailable") { mcp_client.request("ping") }

      mcp_client.version.should be_nil
      mcp_client.server["protocolVersion"].should eq("2025-06-18")
      server.sent.count("initialize").should eq(3)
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

    it "waits for the handshake in progress if a subscription expires before acknowledgment" do
      server = ClientSpec::EndingServer.new
      mcp_client = connected.call(server)
      server.holding_handshake = true
      server.hold(1)
      heard = [] of String
      listener = ClientSpec.fiber { mcp_client.listen({} of String => JSON::Any) { |event| heard << event["method"].as_s; nil } }
      server.held
      server.end_session
      mcp_client.request("tools/list").should eq(session.call(2))
      ClientSpec.finish(listener)

      heard.should eq([CrystalLLM::MCP::Client::ACKNOWLEDGED])
      sent_since_last_check.call(server).count("initialize").should eq(2)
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

  describe "when a subscription on a 2026-07-28 server ends early" do
    tools = {"toolsListChanged" => JSON::Any.new(true)}

    it "cancels it on the server when the caller is interrupted" do
      server = ClientSpec.subscribing(ClientSpec.raising(ClientSpec::Leave.new))

      expect_raises(ClientSpec::Leave) { CrystalLLM::MCP::Client.new(server).listen(tools) { nil } }
      server.cancelled.should eq(["notifications/cancelled"])
    end

    it "finishes cancelling it when stopped meanwhile" do
      steps = [] of String
      stopped = false
      server = ClientSpec.subscribing(ClientSpec.raising(ClientSpec::Leave.new))
      server.cancelling = -> do
        steps << "cancelling"
        stopped = true
        CrystalLLM::Support::Cancellation.pause(0.05)
        steps << "cancelled"
        nil
      end
      checkpoint = Proc(Nil).new { raise CrystalLLM::CancelledError.new if stopped }

      expect_raises(ClientSpec::Leave) do
        CrystalLLM::Support::Cancellation.watch(checkpoint) { CrystalLLM::MCP::Client.new(server).listen(tools) { nil } }
      end
      steps.should eq(%w[cancelling cancelled])
    end

    it "leaves it when the connection failed" do
      server = ClientSpec.subscribing(ClientSpec.raising(CrystalLLM::ConnectionError.new("Gone")))

      expect_raises(CrystalLLM::ConnectionError) { CrystalLLM::MCP::Client.new(server).listen(tools) { nil } }
      server.cancelled.should be_empty
    end

    it "keeps the caller's exit when cancelling fails" do
      server = ClientSpec.subscribing(ClientSpec.updating)
      server.cancelling = -> { raise CrystalLLM::ConnectionError.new("Gone") }

      log = capture_log do
        expect_raises(ClientSpec::Leave) do
          CrystalLLM::MCP::Client.new(server).listen(tools) { raise ClientSpec::Leave.new }
        end
      end
      log.should contain("Could not cancel subscriptions/listen: Gone")
    end
  end
end
