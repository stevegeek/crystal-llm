# ported from spec/ruby_llm/mcp/stdio_spec.rb @ ruby_llm 2.3.0
#
# The servers are shell scripts where ruby_llm runs Ruby ones, and constants
# such as SHUTDOWN_GRACE keep their values, which Crystal cannot stub.
#
# Not ported: the examples of the JRuby and Windows path rules and of a full
# pipe Windows reports as writable, which have no counterpart here, and those
# of IO.select, of the read buffer, and of frozen Strings, since a fiber of
# its own reads the output (see the divergences in stdio.cr).
require "base64"
require "file_utils"
require "../spec_helper"
require "../support/mcp_helpers"
require "../support/mcp_internals"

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

private CHANGE = %({"method":"notifications/tools/list_changed","params":{"_meta":{"io.modelcontextprotocol/subscriptionId":1}}})
private SLOWLY = %(sleep 0.3; read -r line; echo '{"id":1,"read":true}'; read -r line)

private def script(text : String, *, timeout : Float64 = 10.0, &)
  stdio = CrystalLLM::MCP::Stdio.new(["sh", "-c", text], timeout: timeout)
  begin
    yield stdio
  ensure
    stdio.close
  end
end

private def probe : StdioMessage
  message(1, "probe")
end

# A message larger than a pipe takes at once.
private def large(id : Int? = 1) : StdioMessage
  built = {"method" => JSON::Any.new("probe"), "text" => JSON::Any.new("x" * 500_000)}
  built["id"] = JSON::Any.new(id.to_i64) if id
  built
end

private def notice : StdioMessage
  {"method" => JSON::Any.new("notifications/cancelled"), "params" => JSON.parse(%({"requestId": 1}))}
end

private def unavailable(text : Regex, &) : Nil
  expect_raises(CrystalLLM::MCP::Stdio::Unavailable, text) { yield }
end

# Listens in a fiber until the server stops, noting each change as it
# arrives.
private def hearing(stdio : CrystalLLM::MCP::Stdio) : Channel(String)
  heard = Channel(String).new(10)
  spawn do
    stdio.listen(message(1, "subscriptions/listen")) { |change| heard.send(change["method"].as_s) }
  rescue CrystalLLM::MCP::Stdio::Unavailable
    nil
  end
  MCPSpec.eventually { stdio.spec_subscriptions == 1 }.should be_true
  heard
end

private def next_heard(heard : Channel(String)) : String
  select
  when change = heard.receive then change
  when timeout(5.seconds)     then raise "no change arrived"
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

  describe "the command" do
    it "passes a single executable path with spaces to the OS as one argument" do
      with_directory do |directory|
        path = "MCP server.exe"
        File.write(File.join(directory, path), "")

        CrystalLLM::MCP::Stdio.new([path], directory: directory).spec_command
          .should eq({File.join(directory, path), [path]})
      end
    end

    it "resolves a relative working directory before starting the server" do
      stdio = CrystalLLM::MCP::Stdio.new(["MCP server"], directory: "servers")

      stdio.spec_executable_path("MCP server").should eq(File.join(Dir.current, "servers", "MCP server"))
    end

    it "starts a spaced executable relative to the server directory" do
      with_directory do |directory|
        path = File.join(directory, "MCP server")
        File.write(path, %(#!/bin/sh\nread -r request\necho '{"id":1,"result":"ready"}'\nread -r request\n))
        File.chmod(path, 0o700)
        stdio = CrystalLLM::MCP::Stdio.new([File.basename(path)], directory: directory)
        begin
          stdio.request(probe) { }["result"].should eq("ready")
        ensure
          stdio.close
        end
      end
    end

    it "starts a script by the name of its symlink" do
      with_directory do |directory|
        target = File.join(directory, "server")
        path = File.join(directory, "MCP server")
        # The kernel hands a script's interpreter the path it was started by.
        File.write(target, <<-SH)
          #!/bin/sh
          read -r request
          [ "${0##*/}" = "MCP server" ] || exit 3
          echo '{"id":1,"result":"ready"}'
          read -r request
          SH
        File.chmod(target, 0o700)
        File.symlink(target, path)
        stdio = CrystalLLM::MCP::Stdio.new([path], directory: directory)
        begin
          stdio.request(probe) { }["result"].should eq("ready")
        ensure
          stdio.close
        end
      end
    end

    it "follows a symlink before traversing its parent" do
      with_directory do |directory|
        Dir.mkdir_p(File.join(directory, "other/sub"))
        File.symlink("other/sub", File.join(directory, "link"))
        target = File.join(directory, "other/MCP server")
        File.write(target, "")

        path = CrystalLLM::MCP::Stdio.new(["-"], directory: directory).spec_executable_path("link/../MCP server")
        File.same?(path, target).should be_true
      end
    end

    it "checks for spaces even in a path containing invalid UTF-8" do
      with_directory do |directory|
        command = "MCP server\xFF"
        path = File.join(directory, command)
        File.write(path, "")

        CrystalLLM::MCP::Stdio.new([command], directory: directory).spec_command.should eq({path, [command]})
      end
    end

    it "leaves a command line alone when it names a directory" do
      with_directory do |directory|
        Dir.mkdir(File.join(directory, "npx server"))

        CrystalLLM::MCP::Stdio.new(["npx server"], directory: directory).spec_command
          .should eq({"npx", %w[npx server]})
      end
    end

    it "keeps arguments after a spaced executable and leaves bare commands on PATH" do
      with_directory do |directory|
        [["MCP server", "--stdio"], ["server"]].each do |command|
          File.write(File.join(directory, command.first), "")

          CrystalLLM::MCP::Stdio.new(command, directory: directory).spec_command.should eq({command.first, command})
        end
      end
    end

    it "preserves a single command line containing arguments" do
      CrystalLLM::MCP::Stdio.new(["npx -y server"]).spec_command.should eq({"npx", %w[npx -y server]})
    end

    # Crystal-only: Open3.popen2 does this in ruby_llm.
    it "runs a command line that needs a shell in one" do
      CrystalLLM::MCP::Stdio.new(["server | tee log"]).spec_command
        .should eq({"/bin/sh", ["sh", "-c", "server | tee log"]})
    end

    it "reports a command that is not installed as unavailable" do
      unavailable(/crystal-llm-no-such-command could not start: No such file/) { child("crystal-llm-no-such-command") }
    end

    it "reports a directory that does not exist as unavailable" do
      unavailable(/could not start/) { child(directory: "/no/such/directory") }
    end
  end

  it "waits past a check for a server that is slow to answer" do
    script(%(read -r line; sleep 0.7; echo '{"id":1,"slow":true}'; read -r line)) do |stdio|
      stdio.request(probe) { }["slow"].should eq(true)
    end
  end

  it "hears the changes the listener reads itself" do
    script(%(read -r line; echo; echo '#{CHANGE}'; echo '#{CHANGE}'; echo '{"id":1,"result":{}}'; read -r line)) do |stdio|
      heard = [] of String
      reply = stdio.listen(message(1, "subscriptions/listen")) { |change| heard << change["method"].as_s; nil }

      {heard.size, reply.not_nil!["id"]}.should eq({2, 1})
    end
  end

  describe "with an env Proc slower than the timeout" do
    slow = -> { sleep 0.7.seconds; {} of String => String }

    it "gives a request its whole timeout once the server has started" do
      stdio = stdio_for(env: slow, timeout: 0.6)
      stdio.request(probe) { }["id"].should eq(1)
    ensure
      stdio.try(&.close)
    end

    it "gives a notification its whole timeout once the server has started" do
      stdio = CrystalLLM::MCP::Stdio.new(["sh", "-c", "cat > /dev/null"], env: slow, timeout: 0.6)
      stdio.notify(large(nil)).should be_nil
    ensure
      stdio.try(&.close)
    end
  end

  it "holds replies to the server to the deadline of the request" do
    pings = %(i=0; while [ $i -lt 5000 ]; do echo '{"id":'$i',"method":"ping"}'; i=$((i+1)); done 2>/dev/null; sleep 30)
    script(pings, timeout: 60.0) do |stdio|
      stdio.spec_start
      sleep 0.2.seconds
      started = Time.instant

      unavailable(/in time/) { stdio.request(message(-1, "probe"), timeout: 1.0) { } }
      (Time.instant - started).should be < 15.seconds
    end
  end

  describe "a request larger than the pipe buffer" do
    it "times out when the server stops reading" do
      script("sleep 30", timeout: 0.5) { |stdio| unavailable(/in time/) { stdio.request(large) { } } }
    end

    it "stops when the chat is cancelled" do
      script("sleep 30", timeout: 30.0) do |stdio|
        cancelled = Proc(Nil).new { raise CrystalLLM::CancelledError.new }
        expect_raises(CrystalLLM::CancelledError) do
          CrystalLLM::Support::Cancellation.watch(cancelled) { stdio.request(large) { } }
        end
      end
    end

    it "reaches a server that writes more than the pipe buffer before it reads on" do
      writes_first = %(head -c 1 > /dev/null; printf '{"id":0,"text":"'; head -c 500000 /dev/zero | tr '\\0' y; echo '"}'; ) +
                     %(read -r line; echo '{"id":1,"read":true}'; read -r line)
      script(writes_first) { |stdio| stdio.request(large) { }["read"].should eq(true) }
    end

    it "ends the process when only part of the message was written" do
      script("sleep 30", timeout: 0.5) do |stdio|
        process = stdio.spec_start

        unavailable(/in time/) { stdio.request(large) { } }
        stdio.spec_process?.should be_nil
        stopped?(process.pid.to_i64).should be_true
      end
    end

    it "keeps the process when none of the message was written" do
      script("sleep 30", timeout: 0.5) do |stdio|
        stdio.spec_start
        stdio.spec_fill

        unavailable(/in time/) { stdio.request(large) { } }
        stdio.spec_alive?.should be_true
      end
    end

    it "waits for a server that is slow to read" do
      script(SLOWLY) { |stdio| stdio.request(large) { }["read"].should eq(true) }
    end

    it "reports a server that closes its stdout before it reads on" do
      script("exec 1>&-; sleep 30") { |stdio| unavailable(/exited/) { stdio.request(large) { } } }
    end

    it "stops writing to a server that keeps reading past the deadline" do
      script("while :; do head -c 4096 > /dev/null; sleep 0.1; done", timeout: 0.5) do |stdio|
        unavailable(/in time/) { stdio.notify(large(nil)) }
      end
    end

    it "starts the server again for the next request" do
      with_directory do |directory|
        marker = File.join(directory, "stuck")
        script(%([ -e '#{marker}' ] || { touch '#{marker}'; exec sleep 30; }\n#{STDIO_SERVER}), timeout: 1.0) do |stdio|
          stdio.spec_start
          MCPSpec.eventually { File.exists?(marker) }.should be_true

          unavailable(/in time/) { stdio.request(large) { } }
          stdio.request(probe, timeout: 20.0) { }["id"].should eq(1)
        end
      end
    end
  end

  describe "a server that stops reading while it runs" do
    closed_stdin = "exec 0<&-; echo ready; sleep 30"

    it "is reported as exited" do
      script(closed_stdin) do |stdio|
        stdio.spec_start
        sleep 0.2.seconds
        unavailable(/exited/) { stdio.request(probe) { } }
      end
    end

    it "is stopped" do
      script(closed_stdin) do |stdio|
        process = stdio.spec_start
        sleep 0.2.seconds
        unavailable(/exited/) { stdio.notify({"method" => JSON::Any.new("probe")}) }

        stopped?(process.pid.to_i64).should be_true
      end
    end

    it "is reported as exited when its stdin is closed on this side" do
      script(STDIO_SERVER) do |stdio|
        stdio.spec_start
        stdio.spec_stdin.close

        unavailable(/exited/) { stdio.request(probe) { } }
      end
    end
  end

  describe "#cancel" do
    # Answers request 2 with what it read last.
    noting = <<-SH
      seen=nothing
      while read -r line; do
        case $line in
          *'"id":'*) printf '{"id":2,"seen":"%s"}\n' "$seen" ;;
          *cancelled*) seen=cancelled ;;
          *) seen=pad ;;
        esac
      done
      SH

    it "starts no process when none is alive" do
      script(noting) do |stdio|
        stdio.cancel(notice).should be_nil
        stdio.spec_process?.should be_nil
      end
    end

    it "writes the notice when a process is alive" do
      script(noting) do |stdio|
        stdio.request(message(2, "probe")) { }["seen"].should eq("nothing")

        stdio.cancel(notice).should be_nil
        stdio.request(message(2, "probe")) { }["seen"].should eq("cancelled")
      end
    end

    it "writes the notice through a full pipe in a cancelled chat" do
      script("sleep 0.5\n#{noting}") do |stdio|
        stdio.spec_start
        stdio.spec_fill(%({"method":"pad"}\n))

        cancelled = Proc(Nil).new { raise CrystalLLM::CancelledError.new }
        CrystalLLM::Support::Cancellation.watch(cancelled) { stdio.cancel(notice) }.should be_nil
        stdio.request(message(2, "probe"), timeout: 20.0) { }["seen"].should eq("cancelled")
      end
    end

    it "gives up on a notice the server cannot receive" do
      script(noting) do |stdio|
        stdio.spec_start
        stdio.spec_stdin.close

        stdio.cancel(notice).should be_nil
      end
    end
  end

  it "replaces invalid bytes the server writes" do
    script(%(read -r line; printf '{"id":1,"text":"caf\\351 \\342\\202\\254"}\\n'; read -r line)) do |stdio|
      stdio.request(probe) { }["text"].should eq("caf\uFFFD €")
    end
  end

  describe "with a request in flight while a subscription listens" do
    it "hears each change the request reads as soon as it arrives" do
      server = <<-SH
        while read -r line; do
          case $line in *'"id":2'*) echo '#{CHANGE}'; sleep 0.3; echo '#{CHANGE}'; echo '{"id":2,"result":{}}' ;; esac
        done
        SH
      script(server) do |stdio|
        heard = hearing(stdio)
        answered = false
        spawn do
          stdio.request(message(2, "tools/call")) { }
          answered = true
        end

        next_heard(heard)
        answered.should be_false
        next_heard(heard)
        MCPSpec.eventually { answered }.should be_true
      end
    end

    it "hands over a change read while a notification is being written" do
      script(%(read -r line; head -c 1 > /dev/null; echo '#{CHANGE}'; read -r line; read -r line)) do |stdio|
        heard = hearing(stdio)

        stdio.notify(large(nil))

        next_heard(heard).should eq("notifications/tools/list_changed")
      end
    end

    it "hears a change read while a request is being written" do
      change = %({"method":"notifications/tools/list_changed","params":{"_meta":{"io.modelcontextprotocol/subscriptionId":1},"text":")
      server = %(read -r line; head -c 1 > /dev/null; printf '%s' '#{change}'; head -c 500000 /dev/zero | tr '\\0' y; ) +
               %(echo '"}}'; read -r line; read -r line)
      script(server) do |stdio|
        heard = hearing(stdio)
        spawn do
          stdio.request(large(2)) { }
        rescue CrystalLLM::MCP::Stdio::Unavailable
          nil
        end

        next_heard(heard).should eq("notifications/tools/list_changed")
      end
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

    {
      "stops a child while the server waits for it"      => %(sleep 30 </dev/null & echo $! > "$1"; wait),
      "stops a child the server leaves behind on exit"   => %(sleep 30 </dev/null & echo $! > "$1"; cat > /dev/null),
      "stops a child that ignores the request to stop"   => %((trap "" TERM; exec sleep 30 </dev/null) & echo $! > "$1"; wait),
      "stops the server where it is the only one running" => %(echo $$ > "$1"; exec sleep 30 </dev/null),
    }.each do |name, text|
      it name do
        stop_server(text) { |path| stopped?(File.read(path).strip.to_i64).should be_true }
      end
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
