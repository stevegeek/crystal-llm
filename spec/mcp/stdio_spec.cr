# ported from spec/ruby_llm/mcp/stdio_spec.rb @ ruby_llm 2.2.3
require "base64"
require "file_utils"
require "../spec_helper"
require "../support/mcp_helpers"

# ruby_llm's server is a Ruby script that answers each line with its
# environment and directory. This one is a shell script that does the same,
# with the environment as `env` prints it, Base64-encoded to keep the JSON
# simple.
private STDIO_SERVER = <<-SH
  while IFS= read -r line; do
    printf '{"id":1,"env":"%s","directory":"%s"}\\n' "$(env | base64 | tr -d '\\n')" "$(pwd -P)"
  done
  SH

private alias StdioMessage = Hash(String, JSON::Any)

private def message(id : Int, method : String, params : StdioMessage? = nil) : StdioMessage
  built = {"jsonrpc" => JSON::Any.new("2.0"), "id" => JSON::Any.new(id.to_i64), "method" => JSON::Any.new(method)}
  built["params"] = JSON::Any.new(params) if params
  built
end

private def shell : String
  Process.find_executable("sh") || raise "No sh on PATH"
end

private def stdio_for(command : String = shell, **options) : CrystalLLM::MCP::Stdio
  CrystalLLM::MCP::Stdio.new([command, "-c", STDIO_SERVER], **options)
end

private record Probe, env : Hash(String, String), directory : String

private def child(command : String = shell, **options) : Probe
  stdio = stdio_for(command, **options)
  begin
    reply = stdio.request(message(1, "probe")) { }
    env = {} of String => String
    Base64.decode_string(reply["env"].as_s).each_line do |line|
      name, separator, value = line.partition('=')
      env[name] = value unless separator.empty?
    end
    Probe.new(env, reply["directory"].as_s)
  ensure
    stdio.close
  end
end

# ruby_llm restores ENV after each example.
private def keeping_env(&)
  original = ENV.to_h
  begin
    yield
  ensure
    (ENV.keys - original.keys).each { |name| ENV.delete(name) }
    original.each { |name, value| ENV[name] = value }
  end
end

private def with_directory(&)
  directory = File.tempname("crystal_llm_stdio_spec")
  Dir.mkdir(directory)
  begin
    yield directory
  ensure
    FileUtils.rm_rf(directory)
  end
end

private def stopped?(pid : Int64) : Bool
  MCPSpec.eventually(2.0) do
    state = `ps -o stat= -p #{pid}`.strip
    state.empty? || state.starts_with?('Z')
  end
end

# Starts a shell server running *script*, with a file whose name it takes
# as $1, waits until the script writes its pid there, then stops it.
private def stop_server(script : String, &)
  with_directory do |directory|
    path = File.join(directory, "pid")
    stdio = CrystalLLM::MCP::Stdio.new(["sh", "-c", script, "sh", path])
    stdio.notify({"jsonrpc" => JSON::Any.new("2.0"), "method" => JSON::Any.new("notifications/initialized")})
    begin
      MCPSpec.eventually { File.exists?(path) && !File.read(path).strip.empty? }.should be_true
    ensure
      stdio.close
    end
    yield path
  end
end

describe CrystalLLM::MCP::Stdio do
  around_each do |example|
    keeping_env { example.run }
  end

  it "reports a server that is not running when listening to its session" do
    stdio = stdio_for

    expect_raises(CrystalLLM::MCP::Stdio::Unavailable, /exited/) do
      stdio.listen(nil) { }
    end
  end

  it "keeps the application environment from the server" do
    parent = %w[
      FAKE_PROVIDER_API_KEY BUNDLE_GEMFILE BUNDLE_PATH RAILS_ENV SECRET_KEY_BASE NODE_EXTRA_CA_CERTS
      HTTP_PROXY HTTPS_PROXY ALL_PROXY NO_PROXY http_proxy https_proxy all_proxy no_proxy
    ]
    parent.each { |name| ENV[name] = "parent-#{name}" }

    (child.env.keys & parent).should be_empty
  end

  it "passes on the variables a server needs to start" do
    inherited = %w[
      GEM_HOME GEM_PATH HOME LANG LC_ALL LC_CTYPE LOGNAME SHELL TERM TMPDIR USER
      APPDATA COMSPEC HOMEDRIVE HOMEPATH LOCALAPPDATA PATHEXT PROCESSOR_ARCHITECTURE
      PROGRAMDATA PROGRAMFILES PROGRAMFILES(X86) PROGRAMW6432 SYSTEMDRIVE SYSTEMROOT
      TEMP TMP USERNAME USERPROFILE WINDIR
    ].to_h { |name| {name, "inherited-#{name}"} }
    inherited.each { |name, value| ENV[name] = value }

    env = child.env
    inherited.each { |name, value| env[name]?.should eq(value) }
  end

  it "finds the command on the inherited PATH" do
    ENV["PATH"] = File.dirname(shell)

    child(File.basename(shell)).env["PATH"]?.should eq(ENV["PATH"])
  end

  it "leaves out inherited variables the application has not set" do
    ENV.delete("LC_ALL")

    child.env.has_key?("LC_ALL").should be_false
  end

  it "prefers env over the inherited value" do
    ENV["TERM"] = "inherited"

    child(env: {"TERM" => "explicit"}).env["TERM"]?.should eq("explicit")
  end

  it "prefers env over a parent variable it does not inherit" do
    ENV["FAKE_PROVIDER_API_KEY"] = "sk-parent"

    child(env: {"FAKE_PROVIDER_API_KEY" => "sk-explicit"}).env["FAKE_PROVIDER_API_KEY"]?.should eq("sk-explicit")
  end

  it "still starts the server in its directory" do
    with_directory do |directory|
      child(directory: directory).directory.should eq(File.realpath(directory))
    end
  end

  describe "with an env value that raises an I/O error" do
    failing = -> : Hash(String, String) { raise IO::Error.new("token file closed") }

    it "raises it from a request instead of reporting that the server exited" do
      stdio = stdio_for(env: failing)

      expect_raises(IO::Error, "token file closed") do
        stdio.request(message(1, "probe")) { }
      end
    ensure
      stdio.try(&.close)
    end

    it "raises it from a subscription instead of reporting that the server exited" do
      stdio = stdio_for(env: failing)

      expect_raises(IO::Error, "token file closed") do
        stdio.listen(message(1, "subscriptions/listen")) { }
      end
    ensure
      stdio.try(&.close)
    end
  end

  # ruby_llm stubs SHUTDOWN_GRACE to 0.2 seconds; a Crystal constant can't
  # be stubbed, so these wait out the real grace.
  describe "stopping a server that outlives its stdin" do
    it "lets a server finish after its stdin closes" do
      script = %(echo $$ > "$1"; cat > /dev/null; sleep 0.05; touch "$1.done")

      stop_server(script) { |path| File.exists?("#{path}.done").should be_true }
    end

    it "lets a server finish after the request to stop" do
      script = %(trap "sleep 0.05; touch \\"\\$1.done\\"; exit" TERM; echo $$ > "$1"; sleep 30 </dev/null & wait)

      stop_server(script) { |path| File.exists?("#{path}.done").should be_true }
    end

    # Crystal's Process has no process groups, so the server is always the
    # only process signalled, as in ruby_llm where the platform has none.
    it "signals only the server where the platform has no process groups" do
      script = %(echo $$ > "$1"; exec sleep 30 </dev/null)

      stop_server(script) { |path| stopped?(File.read(path).strip.to_i64).should be_true }
    end

    # Crystal-only: the KILL that follows a TERM the server ignores.
    it "kills a server that ignores the request to stop" do
      script = %(trap "" TERM; echo $$ > "$1"; exec sleep 30 </dev/null)

      stop_server(script) { |path| stopped?(File.read(path).strip.to_i64).should be_true }
    end
  end

  # Crystal-only: what the class comment promises, through the fixture
  # server.
  describe "with the fixture server" do
    it "restarts a server that exited" do
      stdio = MCPSpec.stdio
      first = stdio.request(message(1, "spec/env")) { }["result"]["pid"]

      expect_raises(CrystalLLM::MCP::Stdio::Unavailable, /exited/) do
        stdio.request(message(2, "spec/exit")) { }
      end
      stdio.request(message(3, "spec/env")) { }["result"]["pid"].should_not eq(first)
    ensure
      stdio.try(&.close)
    end

    it "expires the session of a legacy server after a restart" do
      stdio = MCPSpec.stdio({"MCP_ERA" => "legacy"})
      legacy = "2025-06-18"

      expect_raises(CrystalLLM::MCP::SessionExpired) do
        stdio.request(message(1, "tools/list"), version: legacy) { }
      end
      stdio.request(message(2, "initialize", {"protocolVersion" => JSON::Any.new(legacy)})) { }
      session = stdio.session
      session.should_not be_nil
      stdio.request(message(3, "tools/list"), version: legacy) { }["result"]["tools"].as_a.should_not be_empty

      expect_raises(CrystalLLM::MCP::Stdio::Unavailable) do
        stdio.request(message(4, "spec/exit"), version: legacy) { }
      end
      error = expect_raises(CrystalLLM::MCP::SessionExpired, /exited/) do
        stdio.request(message(5, "tools/list"), version: legacy) { }
      end
      error.session.should be(session)
      stdio.request(message(6, "tools/list"), version: CrystalLLM::MCP::Client::VERSION) { }.has_key?("id")
        .should be_true
    ensure
      stdio.try(&.close)
    end

    it "times out on a partial line" do
      stdio = MCPSpec.stdio(timeout: 0.5)

      expect_raises(CrystalLLM::MCP::Stdio::Unavailable, /did not answer in time/) do
        stdio.request(message(1, "spec/stall")) { }
      end
    ensure
      stdio.try(&.close)
    end

    it "takes a shorter timeout for one request" do
      stdio = MCPSpec.stdio(timeout: 30.0)
      started = Time.instant

      expect_raises(CrystalLLM::MCP::Stdio::Unavailable, /did not answer in time/) do
        stdio.request(message(1, "spec/stall"), timeout: 0.3) { }
      end
      (Time.instant - started).should be < 5.seconds
    ensure
      stdio.try(&.close)
    end

    it "hands the notifications a request receives to its block, and answers the server's requests" do
      stdio = MCPSpec.stdio
      notifications = [] of StdioMessage
      params = {"name" => JSON::Any.new("slow"), "arguments" => JSON::Any.new({} of String => JSON::Any),
                "_meta" => JSON::Any.new({"progressToken" => JSON::Any.new("p1")})}

      reply = stdio.request(message(1, "tools/call", params)) { |notification| notifications << notification }

      reply["id"].should eq(JSON::Any.new(1_i64))
      notifications.map { |notification| notification["method"].as_s }.uniq.should eq(["notifications/progress"])
      stdio.request(message(2, "ping")) { }["result"].should eq(JSON::Any.new({} of String => JSON::Any))
      stdio.cancel({"jsonrpc" => JSON::Any.new("2.0"), "method" => JSON::Any.new("notifications/cancelled"),
                    "params" => JSON::Any.new({"requestId" => JSON::Any.new(9_i64)})})
      stdio.request(message(3, "spec/cancelled")) { }["result"]["cancelled"].should eq(JSON.parse("[9]"))
    ensure
      stdio.try(&.close)
    end
  end
end
