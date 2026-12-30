# ported from spec/ruby_llm/mcp/outages_spec.rb @ ruby_llm 2.3.0
#
# Upstream answers for https://saas.example.com with WebMock; here a loopback
# server does. Settings that depend on runtime state are blocks and Procs.
require "../spec_helper"
require "../support/chat_helpers"
require "../support/mcp_helpers"

module OutagesSpec
  alias Message = CrystalLLM::MCP::Transport::Message

  # A server whose one tool fails the way the example sets.
  class FakeTransport < CrystalLLM::MCP::Transport
    property failure : Exception | Message | Nil = nil
    property annotations : Message? = nil
    property list_failure : Exception? = nil
    getter lists = 0

    def request(message : Message, *, version : String?, timeout : Float64?,
                headers : Hash(String, String), &on_notification : Message ->) : Message
      # This server sends no notifications. A captured block that is never
      # used crashes the compiler here (Crystal 1.21).
      on_notification
      case message["method"]?.try(&.as_s?)
      when "server/discover"
        result(message, {"supportedVersions" => JSON.parse(%(["2026-07-28"]))})
      when "tools/list"
        @lists += 1
        @list_failure.try { |error| raise error }
        tool = {"name" => JSON::Any.new("create_issue"), "inputSchema" => JSON::Any.new({} of String => JSON::Any)}
        annotations.try { |value| tool["annotations"] = JSON::Any.new(value) }
        result(message, {"tools" => JSON::Any.new([JSON::Any.new(tool)])})
      else
        failure = @failure
        raise failure if failure.is_a?(Exception)

        {"jsonrpc" => JSON::Any.new("2.0"), "id" => message["id"], "error" => JSON::Any.new(failure)}
      end
    end

    def notify(message : Message, *, version : String?) : Nil
    end

    def cancel(notification : Message, *, version : String?) : Nil
    end

    def close : Nil
    end

    private def result(message : Message, value : Message) : Message
      {"jsonrpc" => JSON::Any.new("2.0"), "id" => message["id"], "result" => JSON::Any.new(value)}
    end
  end

  class_property transport = FakeTransport.new

  class Linear < CrystalLLM::MCP
    transport { OutagesSpec.transport }
  end

  class RescuedLinear < CrystalLLM::MCP
    transport { OutagesSpec.transport }
    settings.default_name = "linear"

    rescue_from CrystalLLM::MCP::Error do
      "from the server"
    end
  end

  # The one error CrystalLLM::MCP::Tool has a handler for, below.
  class HandledError < CrystalLLM::MCP::Error
  end

  def self.unavailable(status : Int32, provider_message : String? = nil) : CrystalLLM::MCP::Error
    CrystalLLM::MCP::Error.new(provider_message ? nil : "linear.internal.example answered HTTP #{status}",
      provider_message: provider_message, provider: "linear.internal.example",
      response: CrystalLLM::Transport::Response.new(status: status))
  end

  def self.dropped : CrystalLLM::ConnectionError
    CrystalLLM::ConnectionError.new("Failed to open TCP connection to linear.internal.example:443",
      provider: "linear.internal.example")
  end

  def self.json_error(code : Int32, message : String) : Message
    {"code" => JSON::Any.new(code.to_i64), "message" => JSON::Any.new(message)}
  end

  # Has a chat call the server's tool, which fails with *failure*, and
  # returns what the model was given.
  def self.tool_result(failure : Exception | Message, server : CrystalLLM::MCP = Linear.new) : String
    transport.failure = failure
    ChatSpec.script(ChatSpec.tool_call_message({"call_1", "create_issue", {} of String => JSON::Any}),
      ChatSpec.answer("Done"), ChatSpec.answer("Done"))
    chat = ChatSpec.scripted_chat.with_mcp(server)
    chat.ask("File it")
    chat.messages.find!(&.tool_result?).content.to_s
  end

  def self.event_for(failure : Exception) : CrystalLLM::Support::Instrumentation::Payload
    instrumenter = CaptureInstrumenter.new
    CrystalLLM.config.instrumenter = instrumenter
    tool_result(failure)
    events = instrumenter.events.select { |event| event[0] == "mcp_unreachable.crystal_llm" }
    events.size.should eq(1)
    events.first[1]
  end

  # The server of the rate limit examples.
  class_property url = ""

  # The bearer tokens resolved so far, and whether resolving another raises.
  class_property resolved = 0
  class_property? token_missing = false

  class Tenants < CrystalLLM::MCP
    inputs user : String
    bearer_token { user }
    settings.default_name = "tenants"
  end

  class Counting < CrystalLLM::MCP
    bearer_token { OutagesSpec.token }
    settings.default_name = "counting"
  end

  class RuntimeDirectory < CrystalLLM::MCP
    command MCPSpec.command
    directory { "/no/such/directory" }
  end

  class RuntimePath < CrystalLLM::MCP
    command "crystal-llm-no-such-command"
    env "PATH": -> { "/no/such/path" }
  end

  MODAL_COMMAND = ["sh", "-c", %([ "$MODE" = ready ] || exit 1; exec "$0")] + MCPSpec.command

  class BlockMode < CrystalLLM::MCP
    inputs mode : String
    command MODAL_COMMAND
    env "MODE": -> { mode.to_s }
  end

  class MethodMode < CrystalLLM::MCP
    inputs mode : String
    command MODAL_COMMAND
    env "MODE": :mode_name

    private def mode_name : String
      mode.to_s
    end
  end

  def self.token : String
    raise "no token" if token_missing?

    (self.resolved += 1).to_s
  end

  # Runs the block with a server that answers everything with *status*, and
  # with *losing_token*, leaves no token to resolve after the handshake.
  def self.answering(status : Int32, *, retry_after : Int32 = 3600, losing_token : Bool = false, &) : Nil
    server = MCPStreams::Server.new do |request, reply|
      self.token_missing = losing_token && request.rpc_method == "initialize"
      reply.status(status, headers: {"Retry-After" => retry_after.to_s})
    end
    self.url = server.url
    # Read once, as a literal is, so every object has the same server.
    {Tenants, Counting}.each { |mcp| mcp.settings.url = CrystalLLM::MCP::Setting(String).new(server.url) }
    self.resolved = 0
    self.token_missing = false
    yield
  ensure
    server.try(&.close)
  end

  def self.saas(**settings) : CrystalLLM::MCP
    CrystalLLM.mcp(**settings, url: url)
  end

  def self.saas_as(store : CrystalLLM::MCP::OAuth::CredentialStore) : CrystalLLM::MCP
    CrystalLLM.context { |config| config.mcp_credential_store = store }.mcp(url: url, oauth: {owner: "ada"})
  end

  def self.server_in(directory : String | Path) : CrystalLLM::MCP
    CrystalLLM.mcp(command: MCPSpec.command, directory: directory)
  end

  def self.server_with(env) : CrystalLLM::MCP
    CrystalLLM.mcp(command: "crystal-llm-no-such-command", env: env)
  end

  def self.sits_out(server : CrystalLLM::MCP) : Nil
    CrystalLLM::MCP::Outages.tools(server).should be_empty
  end

  def self.down?(server : CrystalLLM::MCP) : Bool
    CrystalLLM::MCP::Outages.down?(server)
  end

  # Limits a server the first Proc builds, and only that one.
  def self.only_first_down(limited : Proc(CrystalLLM::MCP), other : Proc(CrystalLLM::MCP)) : Nil
    sits_out(limited.call)
    down?(limited.call).should be_true
    down?(other.call).should be_false
  end

  def self.around(&)
    CrystalLLM::MCP::Outages.clear
    self.transport = FakeTransport.new
    begin
      yield
    ensure
      CrystalLLM::MCP::Outages.clear
    end
  end
end

class CrystalLLM::MCP::Tool
  rescue_from OutagesSpec::HandledError do
    "from the MCP tools"
  end
end

describe CrystalLLM::MCP::Outages do
  around_each do |example|
    OutagesSpec.around { example.run }
  end

  # ruby_llm declares a catch-all handler on RubyLLM::Tool for these. Crystal
  # compiles rescue_from handlers into the class, so one on CrystalLLM::Tool
  # would hold for every spec; these run without it.
  describe "with a catch-all handler on every tool" do
    it "still gives the model the outage tool error and sits the server out" do
      server = OutagesSpec::Linear.new
      result = OutagesSpec.tool_result(OutagesSpec.unavailable(503), server)

      result.should contain("The linear MCP server failed")
      CrystalLLM::MCP::Outages.down?(server).should be_true
    end

    it "lets a handler on the MCP class win" do
      server = OutagesSpec::RescuedLinear.new

      OutagesSpec.tool_result(OutagesSpec.unavailable(503), server).should eq("from the server")
      CrystalLLM::MCP::Outages.down?(server).should be_false
    end

    it "lets a handler on MCP::Tool win" do
      server = OutagesSpec::Linear.new
      failure = OutagesSpec::HandledError.new("linear answered HTTP 503",
        response: CrystalLLM::Transport::Response.new(status: 503))

      OutagesSpec.tool_result(failure, server).should eq("from the MCP tools")
      CrystalLLM::MCP::Outages.down?(server).should be_false
    end
  end

  describe "with redacted error messages" do
    it "gives the model what the server wrote" do
      CrystalLLM.config.redact_error_messages = true
      result = OutagesSpec.tool_result(OutagesSpec.json_error(-32_000, "Team ENG is archived"))

      result.should contain("The linear MCP server failed: Team ENG is archived")
    end

    it "gives the model the redacted message when the server wrote nothing" do
      CrystalLLM.config.redact_error_messages = true
      result = OutagesSpec.tool_result(OutagesSpec.json_error(-32_000, " "))

      result.should contain("The linear MCP server failed: The MCP server returned an error (-32000)")
    end

    it "keeps it out of the exception a direct call raises" do
      CrystalLLM.config.redact_error_messages = true
      OutagesSpec.transport.failure = OutagesSpec.json_error(-32_000, "Team ENG is archived")

      error = expect_raises(CrystalLLM::MCP::Error) { OutagesSpec::Linear.new.call(:create_issue) }
      error.message.to_s.should_not contain("archived")
    end

    it "keeps it out of the warning" do
      CrystalLLM.config.redact_error_messages = true
      log = capture_log { OutagesSpec.tool_result(OutagesSpec.unavailable(503, provider_message: "Team ENG is archived")) }

      log.should contain("is unreachable")
      log.should_not contain("archived")
    end
  end

  describe "the warning" do
    it "names the server and the error's class, not the host" do
      log = capture_log { OutagesSpec.tool_result(OutagesSpec.dropped) }

      log.should contain("MCP server linear is unreachable, so its tools sit out: CrystalLLM::ConnectionError\n")
      log.should_not contain("internal.example")
    end

    it "names the status the server answered" do
      log = capture_log { OutagesSpec.tool_result(OutagesSpec.unavailable(503)) }

      log.should contain("MCP server linear is unreachable, so its tools sit out: CrystalLLM::MCP::Error, HTTP 503\n")
    end
  end

  describe "a command that runs in different directories" do
    it "sits out only the directory that is missing" do
      OutagesSpec.sits_out(OutagesSpec.server_in("/no/such/directory"))

      OutagesSpec.down?(OutagesSpec.server_in(Path["/no/such/directory"])).should be_true
      OutagesSpec.down?(OutagesSpec.server_in(Dir.current)).should be_false
    end

    it "sits out a relative directory where it was resolved" do
      resolved = Dir.cd(Dir.tempdir) do
        OutagesSpec.sits_out(OutagesSpec.server_in("no-such-directory"))
        Dir.current
      end

      OutagesSpec.down?(OutagesSpec.server_in(File.join(resolved, "no-such-directory"))).should be_true
      OutagesSpec.down?(OutagesSpec.server_in("no-such-directory")).should be_false
    end

    it "keeps a path through a missing directory apart from the one it leads back to" do
      OutagesSpec.sits_out(OutagesSpec.server_in(File.join(Dir.tempdir, "no-such-directory", "..")))

      OutagesSpec.down?(OutagesSpec.server_in(Dir.tempdir)).should be_false
    end

    it "sits out only the object whose directory depends on runtime state" do
      missing = OutagesSpec::RuntimeDirectory.new

      OutagesSpec.sits_out(missing)
      OutagesSpec.down?(missing).should be_true
      OutagesSpec.down?(OutagesSpec::RuntimeDirectory.new).should be_false
    end

    it "sits out an unset directory only where the command was missing" do
      server = -> { CrystalLLM.mcp(command: "./crystal-llm-no-such-command") }
      Dir.cd(Dir.tempdir) { OutagesSpec.sits_out(server.call) }

      Dir.cd(Dir.tempdir) { OutagesSpec.down?(server.call) }.should be_true
      OutagesSpec.down?(server.call).should be_false
    end
  end

  describe "a command that is looked up in different paths" do
    it "sits out only the path the command is missing from" do
      OutagesSpec.sits_out(OutagesSpec.server_with({PATH: "/no/such/path"}))

      OutagesSpec.down?(OutagesSpec.server_with({"PATH" => "/no/such/path", "TOKEN" => "x"})).should be_true
      OutagesSpec.down?(OutagesSpec.server_with({PATH: Dir.current})).should be_false
    end

    it "tells an empty path from an inherited one" do
      OutagesSpec.sits_out(OutagesSpec.server_with({PATH: nil}))

      OutagesSpec.down?(OutagesSpec.server_with({PATH: ""})).should be_true
      OutagesSpec.down?(OutagesSpec.server_with({TOKEN: "x"})).should be_false
    end

    it "sits out an inherited path only while it stays the same" do
      original = ENV["PATH"]
      begin
        ENV["PATH"] = "/no/such/path"
        OutagesSpec.sits_out(OutagesSpec.server_with({TOKEN: "x"}))

        OutagesSpec.down?(OutagesSpec.server_with({PATH: "/no/such/path"})).should be_true
        ENV["PATH"] = Dir.current
        OutagesSpec.down?(OutagesSpec.server_with({TOKEN: "x"})).should be_false
      ensure
        ENV["PATH"] = original
      end
    end

    it "sits out only the object whose path depends on runtime state" do
      missing = OutagesSpec::RuntimePath.new

      OutagesSpec.sits_out(missing)
      OutagesSpec.down?(missing).should be_true
      OutagesSpec.down?(OutagesSpec::RuntimePath.new).should be_false
    end
  end

  describe "a command with a per-instance environment" do
    {"block"  => ->(mode : String) { OutagesSpec::BlockMode.new(mode: mode).as(CrystalLLM::MCP) },
     "method" => ->(mode : String) { OutagesSpec::MethodMode.new(mode: mode).as(CrystalLLM::MCP) }}.each do |source, build|
      it "keeps an outage local when a #{source} sets a variable other than PATH" do
        down = build.call("offline")
        ready = build.call("ready")

        OutagesSpec.sits_out(down)
        OutagesSpec.down?(down).should be_true
        CrystalLLM::MCP::Outages.tools(ready).map(&.name).should contain("echo")
      ensure
        down.try(&.close)
        ready.try(&.close)
      end
    end
  end

  describe "a rate limit" do
    it "sits the server out only for the bearer token it limited" do
      OutagesSpec.answering(429) do
        OutagesSpec.only_first_down(-> { OutagesSpec::Tenants.new(user: "one").as(CrystalLLM::MCP) },
          -> { OutagesSpec::Tenants.new(user: "two").as(CrystalLLM::MCP) })
      end
    end

    {"the headers"         => {headers: ->(value : String) { {"X-Api-Key" => value} }},
     "a credential header" => {headers: ->(value : String) { {"X-Credential" => value} }}}.each do |name, build|
      it "sits the server out only for #{name} it limited" do
        OutagesSpec.answering(429) do
          OutagesSpec.only_first_down(-> { OutagesSpec.saas(headers: build[:headers].call("one")) },
            -> { OutagesSpec.saas(headers: build[:headers].call("two")) })
        end
      end
    end

    it "sits the server out only for the OAuth owner it limited" do
      OutagesSpec.answering(429) do
        OutagesSpec.only_first_down(-> { OutagesSpec.saas(oauth: {owner: "one"}) },
          -> { OutagesSpec.saas(oauth: {owner: "two"}) })
      end
    end

    it "keeps one limit for the same credential headers in another order" do
      OutagesSpec.answering(429) do
        OutagesSpec.sits_out(OutagesSpec.saas(headers: {"X-Api-Key" => "one", "X-Auth-Token" => "two"}))

        OutagesSpec.down?(OutagesSpec.saas(headers: {"X-Auth-Token" => "two", "X-Api-Key" => "one"})).should be_true
      end
    end

    it "keeps one limit while a request header changes" do
      OutagesSpec.answering(429) do
        limited = ->(request : String) { OutagesSpec.saas(headers: {"X-Api-Key" => "one", "X-Request-Id" => request}) }

        OutagesSpec.sits_out(limited.call("first"))
        OutagesSpec.down?(limited.call("second")).should be_true
      end
    end

    it "sits the server out only for the credential store it limited" do
      OutagesSpec.answering(429) do
        first, second = Array.new(2) { CrystalLLM::MCP::OAuth::MemoryStore.new }

        OutagesSpec.only_first_down(-> { OutagesSpec.saas_as(first) }, -> { OutagesSpec.saas_as(second) })
      end
    end

    # Upstream moves its clock past an hour's backoff.
    it "stops resolving credentials once the backoff ends" do
      OutagesSpec.answering(429, retry_after: 1) do
        OutagesSpec.sits_out(OutagesSpec::Counting.new)
        OutagesSpec.down?(OutagesSpec::Counting.new)
        sleep 1.1.seconds
        resolved = OutagesSpec.resolved

        OutagesSpec.down?(OutagesSpec::Counting.new).should be_false
        OutagesSpec.resolved.should eq(resolved)
      end
    end

    it "goes on without the tools when the credentials of a rate limit cannot be resolved" do
      OutagesSpec.answering(429, losing_token: true) do
        server = OutagesSpec::Counting.new

        OutagesSpec.sits_out(server)
        OutagesSpec.token_missing = false
        OutagesSpec.down?(server).should be_false
      end
    end

    it "warns once while a rate limit lasts on tool calls" do
      server = OutagesSpec::Linear.new
      tool = server.tools.first.as(CrystalLLM::MCP::Tool)
      log = capture_log do
        2.times do
          CrystalLLM::MCP::Outages.failed_call(server, tool, OutagesSpec.unavailable(429))
            .should be_a(CrystalLLM::MCP::Outages::Failure)
        end
      end

      log.scan(/is unreachable/).size.should eq(1)
    end

    it "still sits an unavailable server out for every bearer token" do
      OutagesSpec.answering(503) do
        OutagesSpec.sits_out(OutagesSpec.saas(bearer_token: "one"))

        OutagesSpec.down?(OutagesSpec.saas(bearer_token: "two")).should be_true
      end
    end

    it "sits an unavailable server out before resolving the credentials" do
      OutagesSpec.answering(503) do
        OutagesSpec.sits_out(OutagesSpec.saas)

        OutagesSpec.down?(OutagesSpec.saas(bearer_token: -> { raise "no token"; "never" })).should be_true
      end
    end
  end

  describe "the event" do
    it "names the server and the error's class, not the host" do
      payload = OutagesSpec.event_for(OutagesSpec.dropped)

      payload.should eq({"server" => "linear", "error" => "CrystalLLM::ConnectionError"})
      payload.values.join(' ').should_not contain("internal.example")
    end

    it "carries the status the server answered, without its message" do
      payload = OutagesSpec.event_for(OutagesSpec.unavailable(503))

      payload.should eq({"server" => "linear", "error" => "CrystalLLM::MCP::Error", "status" => 503_i64})
      payload.values.join(' ').should_not contain("internal.example")
    end
  end

  describe "a call that may have partly run" do
    partly_run = "The call may have partly run, so check before trying it again."

    it "says so for a tool that is not idempotent" do
      OutagesSpec.tool_result(OutagesSpec.dropped).should eq(
        %({"error":"The linear MCP server failed: Failed to open TCP connection ) +
        %(to linear.internal.example:443. #{partly_run}"}))
    end

    it "says so when the server failed it with a 5xx status" do
      OutagesSpec.tool_result(OutagesSpec.unavailable(502, provider_message: "Bad gateway."))
        .should eq(%({"error":"The linear MCP server failed: Bad gateway. #{partly_run}"}))
    end

    it "says so for an idempotent tool that is destructive" do
      OutagesSpec.transport.annotations = JSON.parse(%({"idempotentHint": true, "destructiveHint": true})).as_h

      OutagesSpec.tool_result(OutagesSpec.dropped).should contain(partly_run)
    end

    it "says so for an idempotent tool that does not say whether it is destructive" do
      OutagesSpec.transport.annotations = JSON.parse(%({"idempotentHint": true})).as_h

      OutagesSpec.tool_result(OutagesSpec.dropped).should contain(partly_run)
    end

    it "says nothing for an idempotent tool that is not destructive" do
      OutagesSpec.transport.annotations = JSON.parse(%({"idempotentHint": true, "destructiveHint": false})).as_h

      OutagesSpec.tool_result(OutagesSpec.dropped).should_not contain("partly run")
    end

    it "says nothing for a tool that only reads" do
      OutagesSpec.transport.annotations = JSON.parse(%({"readOnlyHint": true})).as_h

      OutagesSpec.tool_result(OutagesSpec.dropped).should_not contain("partly run")
    end

    it "says nothing when the server limited the rate, since it never ran the call" do
      OutagesSpec.tool_result(OutagesSpec.unavailable(429)).should_not contain("partly run")
    end

    it "says nothing when the server answered with a JSON-RPC error" do
      OutagesSpec.tool_result(OutagesSpec.json_error(-32_603, "Internal error")).should_not contain("partly run")
    end
  end

  # Crystal-only: the rest of what the module does. A server reached through
  # a transport object sits out on its own, as each object may reach
  # another server.
  describe "beyond ruby_llm's examples" do
    it "answers right away while the server sits out, and clears" do
      server = OutagesSpec::Linear.new
      tool = server.tools.first.as(CrystalLLM::MCP::Tool)
      OutagesSpec.tool_result(OutagesSpec.unavailable(503), server)

      CrystalLLM::MCP::Outages.down?(server).should be_true
      CrystalLLM::MCP::Outages.down?(OutagesSpec::Linear.new).should be_false
      CrystalLLM::MCP::Outages.calling(server, tool, nil) { "ran" }.as(CrystalLLM::MCP::Outages::Failure)
        .to_h.should eq({"error" => JSON::Any.new("The linear MCP server can't be reached right now")})
      CrystalLLM::MCP::Outages.calling(server, tool, {"task" => JSON::Any.new("t1")}) { "ran" }.should eq("ran")

      CrystalLLM::MCP::Outages.clear
      CrystalLLM::MCP::Outages.down?(server).should be_false
    end

    it "lists no tools for a server that can't be reached, and sits it out" do
      server = OutagesSpec::Linear.new
      OutagesSpec.transport.list_failure = OutagesSpec.dropped
      log = capture_log do
        CrystalLLM::MCP::Outages.tools(server).should be_empty
        CrystalLLM::MCP::Outages.tools(server).should be_empty
      end

      OutagesSpec.transport.lists.should eq(1)
      log.scan(/is unreachable/).size.should eq(1)
    end

    it "raises what listing the tools raises when the server is not unavailable" do
      OutagesSpec.transport.list_failure = OutagesSpec.unavailable(401)

      expect_raises(CrystalLLM::MCP::Error) { CrystalLLM::MCP::Outages.tools(OutagesSpec::Linear.new) }
    end

    it "waits as long as the server's Retry-After asks" do
      headers = ::HTTP::Headers{"Retry-After" => "1"}
      OutagesSpec.transport.list_failure = CrystalLLM::MCP::Error.new("busy",
        response: CrystalLLM::Transport::Response.new(status: 503, headers: headers))
      server = OutagesSpec::Linear.new
      CrystalLLM::MCP::Outages.tools(server)
      CrystalLLM::MCP::Outages.down?(server).should be_true

      sleep 1.1.seconds

      CrystalLLM::MCP::Outages.down?(server).should be_false
    end

    it "raises what a server refuses, without sitting it out" do
      server = OutagesSpec::Linear.new
      tool = server.tools.first.as(CrystalLLM::MCP::Tool)
      refused = OutagesSpec.unavailable(401)

      CrystalLLM::MCP::Outages.failed_call(server, tool, refused).should be_nil
      CrystalLLM::MCP::Outages.failed_call(server, tool, ArgumentError.new("not the server's")).should be_nil
      CrystalLLM::MCP::Outages.down?(server).should be_false
    end
  end
end
