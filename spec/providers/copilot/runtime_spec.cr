# ported from spec/ruby_llm/providers/copilot/runtime_spec.rb @ ruby_llm 2.3.0
#
# Upstream stubs Open3, Process.kill, and SecureRandom.uuid; here a Runtime
# subclass talks to a pair of IOs and fixes the session id, and one example
# runs a script named `copilot` for real, to check its arguments, its
# environment, and that its process group is stopped.
#
# Not ported: a nil `request_timeout` (the option is an Int32; 0 is), and the
# fractional ones are 1 second.
require "../../spec_helper"
require "../../support/acp_helpers"

private alias Runtime = CrystalLLM::Providers::Copilot::Runtime
private alias Exchange = CrystalLLM::Protocols::Copilot::Exchange

private class PipedRuntime < Runtime
  getter input = IO::Memory.new
  getter stops = 0
  property output : IO = IO::Memory.new
  property limit : Int32 = Exchange::MAX_BYTES
  # What the clock reads, in seconds, staying at the last.
  property times = [] of Float64
  property on_stop : Proc(Nil)? = nil

  @start : Time::Instant = Time.instant

  protected def open(dir : String, &block : IO, IO, Proc(Nil) -> Hash(String, JSON::Any)) : Hash(String, JSON::Any)
    stop = -> do
      @stops += 1
      @on_stop.try(&.call)
      nil
    end
    begin
      block.call(input, output, stop)
    ensure
      stop.call
    end
  end

  protected def exchange(input : IO, output : IO) : Exchange
    Exchange.new(input, output, budget: limit, session_id: "session")
  end

  protected def now : Time::Instant
    return super if times.empty?

    @start + (times.size > 1 ? times.shift : times.first).seconds
  end

  def requests : Array(JSON::Any)
    io = IO::Memory.new(input.to_slice)
    Array.new(4) do
      size = (io.gets("\r\n\r\n") || raise "No request")[/\d+/].to_i
      JSON.parse(io.read_string(size))
    end
  end
end

# A real process, in a session with a known id.
private class SessionRuntime < Runtime
  protected def exchange(input : IO, output : IO) : Exchange
    Exchange.new(input, output, session_id: "session")
  end
end

private def config(timeout : Int32 = 300) : CrystalLLM::Configuration
  CrystalLLM.context do |config|
    config.copilot_token = "private-test-token"
    config.request_timeout = timeout
  end.config
end

private def payload : CrystalLLM::Protocol::Payload
  CrystalLLM::Support::JSONValue.object(model: "test", stream: true, instructions: "Brief", transcript: "Question é",
    tools: [{name: "weather", description: "Forecast", input_schema: {type: "object"}}])
end

private def frame(**fields) : String
  body = {jsonrpc: "2.0"}.merge(fields).to_json
  "Content-Length: #{body.bytesize}\r\n\r\n#{body}"
end

private def event(type : String, *, session : String = "session", **data) : String
  frame(method: "session.event", params: {sessionId: session, event: {type: type, data: data.to_h}})
end

private NONE = {} of String => String

private def session_frames(*events : String) : String
  [frame(method: "account.authChanged"), frame(id: 1, result: {protocolVersion: 4}),
   frame(id: 2, result: {sessionId: "session"}), frame(id: 3, result: NONE),
   frame(id: 4, result: {messageId: "msg"}), *events].join
end

private def call(runtime : Runtime) : Hash(String, JSON::Any)
  runtime.call(payload) { }
end

private def runtime(*frames : String, timeout : Int32 = 300) : PipedRuntime
  runtime = PipedRuntime.new(config(timeout))
  runtime.output = IO::Memory.new(frames.join)
  runtime
end

private def piped_runtime(output : IO, timeout : Int32) : PipedRuntime
  runtime = PipedRuntime.new(config(timeout))
  runtime.output = output
  runtime
end

private def raised(&) : Exception?
  yield
  nil
rescue error
  error
end

describe CrystalLLM::Providers::Copilot::Runtime do
  it "streams a complete reply through the CLI with the token only in session.create" do
    runtime = runtime(session_frames(
      event("assistant.message_delta", deltaContent: "Hi"), event("assistant.message", content: "Hi!"),
      event("assistant.message", session: "other", content: "private"), event("session.idle")))
    chunks = [] of String
    runtime.call(payload) { |chunk| chunks << chunk }.should eq({"text" => "Hi!"})

    chunks.should eq(["Hi"])
    requests = runtime.requests
    requests.map(&.["method"].as_s).should eq(%w[connect session.create session.options.update session.send])
    requests.map(&.["id"].as_i).should eq([1, 2, 3, 4])
    requests.last["params"].should eq(JSON.parse({sessionId: "session", prompt: "Question é"}.to_json))
    runtime.input.to_s.scan("private-test-token").size.should eq(1)
    requests[2]["params"].should eq(JSON.parse(<<-JSON))
      {"sessionId": "session", "instructions": {"skipCustomInstructions": true},
       "tools": {"manageScheduleEnabled": false}, "plugins": {"installed": []},
       "skills": {"includedBuiltinSkills": []}}
      JSON
    settings = requests[1]["params"]
    settings["workingDirectory"].as_s.should_not be_empty
    settings["systemMessage"]["content"].as_s.should start_with("Brief\n")
    settings.as_h.reject("workingDirectory", "systemMessage").should eq(json_hash(<<-JSON))
      {"sessionId": "session", "model": "test", "enableConfigDiscovery": false,
       "github": {"token": "private-test-token", "telemetryEnabled": false}, "permissions": {"request": true},
       "events": {"streaming": true, "includeSubAgentStreamingEvents": false},
       "tools": {"definitions": [{"name": "crystal_llm_0", "description": "weather Forecast",
                                  "parameters": {"type": "object"}, "skipPermission": true, "hasHandler": true,
                                  "defer": "never"}],
                 "availableTools": ["custom:crystal_llm_0"], "excludedTools": ["builtin:*", "mcp:*"]},
       "skills": {"enabled": false}, "hooks": {"enableRepositoryHooks": false},
       "git": {"enableHostGitOperations": false}, "instructions": {"onDemandDiscovery": false},
       "agents": {"localDiscoveryOnly": true},
       "state": {"enableCrossSessionStore": false, "infiniteSessions": {"enabled": false},
                 "memory": {"enabled": false}, "skipEmbeddingRetrieval": true},
       "inference": {"allowMultipleToolCalls": false}}
      JSON
    runtime.stops.should eq(1)
  end

  it "runs the CLI in its own directory, environment, and process group" do
    ACPSpec.with_command("copilot", <<-SH) do |dir|
      here=$(dirname "$0")
      echo "$@" > "$here/args"
      env > "$here/env"
      pwd > "$here/pwd"
      cat "$here/frames"
      sleep 30 &
      echo $! > "$here/helper"
      cat > "$here/input"
      SH
      File.write(File.join(dir, "frames"), session_frames(event("assistant.message", content: "OK"), event("session.idle")))
      # The answer waits for the helper, so that there is one to stop.
      SessionRuntime.new(config).call(payload) { }.should eq({"text" => "OK"})

      File.read(File.join(dir, "args")).chomp
        .should eq("--headless --stdio --no-auto-login --no-auto-update --log-level none")
      home = File.read(File.join(dir, "pwd")).chomp
      env = File.read_lines(File.join(dir, "env"))
      %w[HOME TMPDIR COPILOT_HOME].each { |name| env.should contain("#{name}=#{home}") }
      (env.map(&.partition('=').first) - %w[HOME TMPDIR COPILOT_HOME PATH PWD OLDPWD SHLVL _]).should be_empty
      env.join.should_not contain("private-test-token")
      Dir.exists?(home).should be_false
    end
  end

  it "ignores unrelated notifications and informational events while waiting for the answer" do
    call(runtime(session_frames(frame(method: "account.authChanged"), event("assistant.turn_start"),
      event("assistant.message_delta", deltaContent: "Ready"), event("assistant.message", content: "Ready"),
      event("session.idle")))).should eq({"text" => "Ready"})
  end

  it "rejects a header too long to read within the frame limit" do
    expect_raises(CrystalLLM::Error, /frame size/) { call(runtime("Content-Length: #{"0" * 128}1\r\n\r\n{")) }
  end

  it "rejects truncated bodies even when the remaining bytes form complete JSON" do
    body = {jsonrpc: "2.0", id: 1, result: {protocolVersion: 4}}.to_json
    ["", body].each do |partial|
      expect_raises(CrystalLLM::Error, "Invalid Copilot frame") do
        call(runtime("Content-Length: #{body.bytesize + 1}\r\n\r\n#{partial}"))
      end
    end
  end

  it "returns only a registered tool to the approval loop" do
    call(runtime(session_frames(
      event("external_tool.requested", toolName: "crystal_llm_0", arguments: {city: "Paris"}))))
      .should eq(json_hash(%({"call":"weather","arguments":{"city":"Paris"}})))
  end

  it "accepts a tool request with no arguments" do
    call(runtime(session_frames(event("external_tool.requested", toolName: "crystal_llm_0"))))
      .should eq(json_hash(%({"call":"weather","arguments":{}})))
  end

  %w[external_tool.requested permission.requested user_input.requested session.error].each do |type|
    it "refuses unexpected #{type}" do
      expect_raises(CrystalLLM::Error, /Unexpected Copilot tool|could not complete/) do
        call(runtime(session_frames(event(type, toolName: "shell"))))
      end
    end
  end

  it "redacts malformed output even if the CLI has already exited" do
    expect_raises(CrystalLLM::Error, "Invalid Copilot frame") { call(runtime("Content-Length: 7\r\n\r\nprivate")) }
    ACPSpec.with_command("copilot", "printf 'Content-Length: 7\\r\\n\\r\\nprivate'") do
      # The CLI may be gone before it was sent anything.
      error = raised { call(SessionRuntime.new(config)) }
      error.should be_a(CrystalLLM::Error)
      error.try(&.message).to_s.should_not contain("private")
    end
  end

  [File::NotFoundError.new("gone", file: "gone"), IO::EOFError.new, IO::Error.new("Broken pipe")].each do |failure|
    it "preserves #{failure.class} raised by the stream callback" do
      runtime = runtime(session_frames(event("assistant.message_delta", deltaContent: "Hi"), event("session.idle")))
      raised { runtime.call(payload) { raise failure } }.should be(failure)
      runtime.stops.should eq(1)
    end
  end

  it "fails a step that ended without an answer" do
    expect_raises(CrystalLLM::ConnectionError, /disconnected/) do
      call(runtime(session_frames(event("assistant.message", content: "partial"))))
    end
  end

  describe "when the request deadline passes" do
    it "terminates the CLI process group" do
      reader, writer = IO.pipe
      runtime = piped_runtime(reader, 1)
      runtime.on_stop = -> { writer.close }
      error = expect_raises(CrystalLLM::ConnectionError, /timed out/) { call(runtime) }
      error.timeout?.should be_true
      (runtime.stops >= 1).should be_true
    end

    [5, 0].each do |timeout|
      it "leaves the CLI running until the deadline with request_timeout #{timeout}" do
        reader, writer = IO.pipe
        runtime = piped_runtime(reader, timeout)
        spawn do
          sleep 50.milliseconds
          writer << session_frames(event("assistant.message", content: "OK"), event("session.idle"))
          writer.flush
        end
        call(runtime).should eq({"text" => "OK"})
        runtime.stops.should eq(1)
      end
    end

    it "drops output read once the deadline is reached" do
      runtime = runtime(session_frames(event("assistant.message_delta", deltaContent: "Late"), event("session.idle")),
        timeout: 1)
      runtime.times = [0.0, 1.0]
      chunks = [] of String
      expect_raises(CrystalLLM::ConnectionError, /timed out/) { runtime.call(payload) { |chunk| chunks << chunk } }
      chunks.should be_empty
    end

    it "preserves a callback failure even after the deadline" do
      runtime = runtime(session_frames(event("assistant.message_delta", deltaContent: "Hi"), event("session.idle")),
        timeout: 1)
      runtime.times = [0.0, 0.1, 1.0]
      failure = CrystalLLM::Error.new("stream failed")
      raised { runtime.call(payload) { raise failure } }.should be(failure)
      runtime.stops.should eq(1)
    end

    it "reports a CLI that stops at the deadline as a timeout" do
      runtime = runtime(session_frames(""), timeout: 1)
      runtime.times = [0.0, 1.0]
      expect_raises(CrystalLLM::ConnectionError, /timed out/) { call(runtime) }
    end

    it "lets a running stream callback finish, then drops what the CLI buffered" do
      runtime = runtime(session_frames(event("assistant.message_delta", deltaContent: "Hi"),
        event("assistant.message_delta", deltaContent: " there"), event("assistant.message", content: "Hi there"),
        event("session.idle")), timeout: 1)
      chunks = [] of String
      expect_raises(CrystalLLM::ConnectionError, /timed out/) do
        runtime.call(payload) do |chunk|
          sleep 1.2.seconds
          chunks << chunk
        end
      end
      chunks.should eq(["Hi"])
    end
  end

  it "counts headers and bodies across the whole stream, up to the byte limit" do
    frames = session_frames(event("assistant.message", content: "OK"), event("session.idle"))
    exact = runtime(frames)
    exact.limit = frames.bytesize
    call(exact).should eq({"text" => "OK"})

    short = runtime(frames)
    short.limit = frames.bytesize - 1
    expect_raises(CrystalLLM::Error, /4 MiB response limit/) { call(short) }
  end

  it "rejects an oversized frame before reading its body" do
    ["4194305", "9" * 19].each do |size|
      expect_raises(CrystalLLM::Error, /4 MiB response limit|frame size/) do
        call(runtime("Content-Length: #{size}\r\n\r\n"))
      end
    end
  end

  it "rejects invalid frame sizes" do
    ["Content-Length: 0\r\n\r\n", "invalid\r\n\r\n"].each do |header|
      expect_raises(CrystalLLM::Error, /frame size/) { call(runtime(header)) }
    end
  end

  it "requires a compatible runtime and matching session" do
    expect_raises(CrystalLLM::ConfigurationError, /version 4/) do
      call(runtime(frame(id: 1, result: {protocolVersion: 3})))
    end
    expect_raises(CrystalLLM::Error, /Unexpected Copilot session/) do
      call(runtime(frame(id: 1, result: {protocolVersion: 4}), frame(id: 2, result: {sessionId: "wrong"})))
    end
  end

  it "rejects malformed or mismatched RPC replies" do
    [frame(id: 2, result: NONE), frame(id: 1, result: [] of String, error: NONE), frame(id: 1, result: NONE, error: NONE),
     frame(id: 1, result: [] of String), frame(jsonrpc: "1.0", id: 1, result: NONE)].each do |reply|
      expect_raises(CrystalLLM::Error, /rejected|Invalid Copilot frame/) { call(runtime(reply)) }
    end
  end

  it "reports a missing CLI" do
    ACPSpec.with_path("/no/such/dir") do
      expect_raises(CrystalLLM::ConfigurationError, /standalone/) { call(Runtime.new(config)) }
    end
  end
end
