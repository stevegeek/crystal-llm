# ported from spec/ruby_llm/mcp/outages_spec.rb @ ruby_llm 2.2.3
require "../spec_helper"
require "../support/chat_helpers"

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
