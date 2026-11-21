# Crystal-only: specs for CrystalLLM::MXC, the in-tree counterpart of the mxc
# gem 0.4.1. The examples that start a sandbox are pending where its backend
# cannot run on this machine.
require "./spec_helper"
require "file_utils"

class MXCSpecSkillSandbox < CrystalLLM::MXC::Sandbox
  readable "/srv/skills"
  writable "/srv/out"
  env({"LANG" => "C.UTF-8"})
  timeout 30
  limits cpu_time: 60, memory: 2_i64 * 1024**3
  priority :low
end

class MXCSpecChildSandbox < MXCSpecSkillSandbox
  timeout 10
  denied "/srv/skills/secret"
end

private def with_directory(&)
  directory = File.tempname("crystal_llm-mxc-spec")
  Dir.mkdir(directory)
  directory = File.realpath(directory)
  begin
    yield directory
  ensure
    FileUtils.rm_rf(directory)
  end
end

# Marks the running example pending unless *backend* can run here.
private def require_backend!(backend : String) : Nil
  availability = CrystalLLM::MXC.availability(backend: backend)
  pending!("#{backend} cannot run here: #{availability.reason}") unless availability.supported?
end

private def landlock_sandbox(**options) : CrystalLLM::MXC::Sandbox
  CrystalLLM::MXC::Sandbox.new(**options, backend: :landlock, timeout: 10)
end

private def python? : Bool
  !Process.find_executable("python3").nil?
end

describe CrystalLLM::MXC::Sandbox do
  it "starts from the defaults its class and its parents declare" do
    sandbox = MXCSpecSkillSandbox.new

    {sandbox.readable, sandbox.writable, sandbox.env, sandbox.timeout}
      .should eq({["/srv/skills"], ["/srv/out"], {"LANG" => "C.UTF-8"}, 30.0})
    sandbox.limits.should eq({"cpu_time" => 60.0, "memory" => 2_i64 * 1024**3})
    sandbox.priority.should eq("low")
    child = MXCSpecChildSandbox.new
    {child.timeout, child.readable, child.denied}.should eq({10.0, ["/srv/skills"], ["/srv/skills/secret"]})
    MXCSpecSkillSandbox.new.denied.should be_empty
  end

  it "applies options through the setters, and keeps copies apart" do
    sandbox = CrystalLLM::MXC::Sandbox.new(readable: ["app"], network: {allow: ["pypi.org"]}, directory: "app",
      backend: :landlock, limits: {cpu_time: 2.5}, libraries: false)
    copy = sandbox.dup.with_readable("more").with_env({"A" => 1})

    {sandbox.readable, sandbox.network, sandbox.directory, sandbox.backend}
      .should eq({["app"], {allow: ["pypi.org"]}, "app", "landlock"})
    sandbox.limits.should eq({"cpu_time" => 2.5})
    sandbox.libraries.should be_false
    sandbox.env.should be_empty
    {copy.readable, copy.env}.should eq({["app", "more"], {"A" => "1"}})
    sandbox.with_readable(nil).readable.should be_empty
    sandbox.with_limits(nil).limits.should be_empty
    sandbox.with_network(nil).network.should be_false
  end

  it "rejects settings it does not know" do
    sandbox = CrystalLLM::MXC::Sandbox.new
    expect_raises(ArgumentError, /unknown backend :docker/) { sandbox.with_backend(:docker) }
    expect_raises(ArgumentError, /timeout must be a positive number/) { sandbox.with_timeout(0) }
    expect_raises(ArgumentError, /unknown limit :disk/) { sandbox.with_limits(disk: 1) }
    expect_raises(ArgumentError, /memory must be a positive number/) { sandbox.with_limits(memory: -1) }
    expect_raises(ArgumentError, /unknown priority :urgent/) { sandbox.with_priority(:urgent) }
    expect_raises(ArgumentError, /not both/) { sandbox.with_network(false, allow: ["pypi.org"]) }
  end

  it "falls back to the global configuration" do
    CrystalLLM::MXC.config.timeout = 45
    begin
      sandbox = CrystalLLM::MXC::Sandbox.new
      {sandbox.timeout, sandbox.backend, sandbox.priority}.should eq({45.0, "auto", "normal"})
    ensure
      CrystalLLM::MXC.config.timeout = nil
    end
  end

  it "describes itself" do
    MXCSpecSkillSandbox.new.with_libraries_of("ruby").inspect.should eq(
      %(#<MXCSpecSkillSandbox backend="auto" network=false readable=["/srv/skills"] writable=["/srv/out"] ) +
      %(timeout=30.0 limits={"cpu_time" => 60.0, "memory" => 2147483648} priority="low" libraries_of=["ruby"]>))
    MXCSpecSkillSandbox.new.resources.should eq({"cpu_time_ms" => 60_000_i64, "memory_mb" => 2048_i64, "priority" => "low"})
    CrystalLLM::MXC::Sandbox.new.resources.should be_nil
  end

  it "refuses network access on Landlock and process limits, which do not run here" do
    error = expect_raises(CrystalLLM::MXC::UnsupportedError, /Network access is not supported on Landlock/) do
      CrystalLLM::MXC::Sandbox.new(network: true, backend: :landlock).run("true")
    end
    error.remediation.not_nil!.should contain("network: false")
    expect_raises(CrystalLLM::MXC::UnsupportedError, /Host allow-lists are not supported on Landlock/) do
      CrystalLLM::MXC::Sandbox.new(backend: :landlock).with_network(allow: ["pypi.org"]).run("true")
    end
    expect_raises(CrystalLLM::MXC::UnsupportedError, /Process limits are not supported/) do
      CrystalLLM::MXC::Sandbox.new(limits: {processes: 4}).run("true")
    end
    CrystalLLM::MXC::Sandbox.new(network: true, backend: :landlock).supported?.should be_false
    CrystalLLM::MXC.supports?(:process_limit).should be_false
  end
end

describe CrystalLLM::MXC::Bubblewrap do
  it "lays the baseline down first, then the policy, the deepest path last and the strictest intent" do
    args = CrystalLLM::MXC::Bubblewrap.arguments("echo hi", readonly: ["/data", "/data/secrets/key"],
      readwrite: ["/data/out", "/data"], denied: ["/data/secrets", "/data/secret.txt"],
      denied_files: Set{"/data/secret.txt"}, env: [{"PATH", "/usr/bin"}], directory: "/data", as_pid_1: false,
      status_fd: 3)

    args.first(5).should eq(%w[--unshare-user --unshare-pid --unshare-ipc --unshare-uts --die-with-parent])
    args.should contain("--unshare-net")
    args.should_not contain("--as-pid-1")
    policy = args.join(" ")
    policy.should contain("--ro-bind /data /data")
    policy.should_not contain("--bind /data /data")
    policy.index!("--ro-bind /data /data").should be < policy.index!("--tmpfs /data/secrets")
    policy.index!("--tmpfs /data/secrets").should be < policy.index!("--ro-bind /data/secrets/key /data/secrets/key")
    policy.should contain("--ro-bind /dev/null /data/secret.txt")
    policy.should contain("--bind /data/out /data/out")
    policy.index!("--tmpfs /tmp").should be < policy.index!("--ro-bind /data /data")
    args.last(8).should eq(["--clearenv", "--setenv", "PATH", "/usr/bin", "--", "sh", "-c", "echo hi"])
    policy.should contain("--chdir /data --json-status-fd 3")
  end

  it "mounts a granted symlink's target and recreates the link, as bwrap cannot mount over a link" do
    with_directory do |directory|
      Dir.mkdir(File.join(directory, "real"))
      File.write(File.join(directory, "real", "resolv.conf"), "nameserver 192.0.2.1\n")
      link = File.join(directory, "resolv.conf")
      File.symlink("real/resolv.conf", link)
      File.symlink(File.join(directory, "missing"), File.join(directory, "dangling"))
      target = File.realpath(File.join(directory, "real", "resolv.conf"))

      links = CrystalLLM::MXC::Bubblewrap.symlinks([directory, link, File.join(directory, "dangling")])
      links.should eq({link => {"real/resolv.conf", target}})

      args = CrystalLLM::MXC::Bubblewrap.arguments("true", readonly: [directory, link], readwrite: [] of String,
        denied: [] of String, denied_files: Set(String).new, env: [] of {String, String}, directory: nil,
        as_pid_1: false, status_fd: nil, symlinks: links)
      policy = args.join(" ")
      policy.should contain("--ro-bind #{directory} #{directory}")
      policy.should contain("--ro-bind #{target} #{target}")
      policy.should_not contain("--ro-bind #{link} #{link}")
      policy.index!("--ro-bind #{target} #{target}").should be < policy.index!("--symlink real/resolv.conf #{link}")
    end
  end

  it "gives the command PATH, HOME, and TERM unless its environment names them" do
    CrystalLLM::MXC::Bubblewrap.environment({"TERM" => "dumb", "A" => "1"}, "/work").should eq([
      {"PATH", CrystalLLM::MXC::Bubblewrap::DEFAULT_PATH}, {"HOME", "/work"}, {"TERM", "dumb"}, {"A", "1"},
    ])
  end

  it "runs a command on Bubblewrap, hiding what the policy denies" do
    require_backend!("bubblewrap")
    with_directory do |directory|
      Dir.mkdir(File.join(directory, "secret"))
      File.write(File.join(directory, "secret/key"), "hidden")
      File.write(File.join(directory, "notes"), "shown")
      sandbox = CrystalLLM::MXC::Sandbox.new(backend: :bubblewrap, readable: [directory],
        denied: [File.join(directory, "secret")], timeout: 10)

      result = sandbox.with_directory(directory).run("cat notes; ls secret | wc -l; (echo x > notes) 2>/dev/null || echo read-only")

      result.stdout.should eq("shown0\nread-only\n")
      result.backend.should eq("bubblewrap")
      File.read(File.join(directory, "notes")).should eq("shown")
    end
  end
end

describe CrystalLLM::MXC::Landlock do
  it "maps each grant onto the rights its ABI handles" do
    read = CrystalLLM::MXC::Landlock.rights(:read_execute, 9, true)
    (read & CrystalLLM::MXC::Landlock::AccessFs.write(9)).should eq(0)
    write = CrystalLLM::MXC::Landlock.rights(:read_write, 9, true)
    (write & (CrystalLLM::MXC::Landlock::AccessFs::WRITE_FILE | CrystalLLM::MXC::Landlock::AccessFs::TRUNCATE | CrystalLLM::MXC::Landlock::AccessFs::MAKE_REG | CrystalLLM::MXC::Landlock::AccessFs::RESOLVE_UNIX)).should_not eq(0)
    (write & (CrystalLLM::MXC::Landlock::AccessFs::MAKE_CHAR | CrystalLLM::MXC::Landlock::AccessFs::MAKE_BLOCK | CrystalLLM::MXC::Landlock::AccessFs::IOCTL_DEV)).should eq(0)
    (CrystalLLM::MXC::Landlock.rights(:read_write_device, 3, false) & ~CrystalLLM::MXC::Landlock::AccessFs.all(3)).should eq(0)
    (CrystalLLM::MXC::Landlock.rights(:read_write_device, 5, false) & CrystalLLM::MXC::Landlock::AccessFs::IOCTL_DEV).should_not eq(0)
    (CrystalLLM::MXC::Landlock.rights(:read_write, 9, false) & ~CrystalLLM::MXC::Landlock::AccessFs.file(9)).should eq(0)
  end

  it "refuses ABIs that cannot stop truncation, and says what is missing" do
    expect_raises(CrystalLLM::MXC::Landlock::Unavailable, /ABI 2 is too old/) do
      CrystalLLM::MXC::Landlock.interpret(2, Errno::NONE)
    end
    expect_raises(CrystalLLM::MXC::Landlock::Unavailable, /built without it/) do
      CrystalLLM::MXC::Landlock.interpret(-1, Errno::ENOSYS)
    end
    expect_raises(CrystalLLM::MXC::Landlock::Unavailable, /not enabled/) do
      CrystalLLM::MXC::Landlock.interpret(-1, Errno::EOPNOTSUPP)
    end
    CrystalLLM::MXC::Landlock.interpret(12, Errno::NONE).effective.should eq(9)
    CrystalLLM::MXC::Landlock::Abi.new(4).gaps.size.should eq(2)
    CrystalLLM::MXC::Landlock::Abi.new(9).gaps.should be_empty
  end

  it "plans the policy's grants over the baseline, and refuses what Landlock would widen" do
    with_directory do |directory|
      Dir.mkdir_p(File.join(directory, "work/inner"))
      grants = CrystalLLM::MXC::Landlock.plan([] of String, [File.join(directory, "work")], ["/etc/shadow"], nil)

      grants.should contain(CrystalLLM::MXC::Landlock::Grant.new(File.join(directory, "work"), :read_write))
      grants.map(&.path).should_not contain("/etc")
      grants.map(&.path).should contain("/etc/hostname") if File.exists?("/etc/hostname")
      grants.map(&.path).should_not contain("/etc/shadow")
      expect_raises(CrystalLLM::MXC::Error, /lies inside readwritePaths entry/) do
        CrystalLLM::MXC::Landlock.plan([File.join(directory, "work/inner")], [File.join(directory, "work")],
          [] of String, nil)
      end
      expect_raises(CrystalLLM::MXC::Error, /deniedPaths entry .* lies inside/) do
        CrystalLLM::MXC::Landlock.plan([] of String, [File.join(directory, "work")],
          [File.join(directory, "work/inner")], nil)
      end
      expect_raises(CrystalLLM::MXC::Error, /cannot be granted/) do
        CrystalLLM::MXC::Landlock.plan([File.join(directory, "missing")], [] of String, [] of String, nil)
      end
    end
  end

  it "restricts the command to its grants, after no_new_privs and with a seccomp filter" do
    require_backend!("landlock")
    with_directory do |directory|
      File.write(File.join(directory, "in.txt"), "granted")
      Dir.mkdir(File.join(directory, "out"))
      sandbox = landlock_sandbox(readable: [File.join(directory, "in.txt")], writable: [File.join(directory, "out")])
      code = "cat #{directory}/in.txt; echo; echo made > #{directory}/out/made.txt && echo wrote; " \
             "(echo x > #{directory}/escape.txt) 2>/dev/null || echo refused; " \
             "(ls #{Process.quote(Path.home.to_s)} >/dev/null 2>&1 && echo home) || echo no-home; " \
             "grep -E '^(NoNewPrivs|Seccomp):' /proc/self/status | tr -s '\\t' ' '; " \
             "echo tmp > \"$TMPDIR/scratch\" && echo private-tmp"

      result = sandbox.run(code)

      result.stdout.lines.should eq(["granted", "wrote", "refused", "no-home", "NoNewPrivs: 1", "Seccomp: 2",
                                     "private-tmp"])
      result.backend.should eq("landlock")
      File.read(File.join(directory, "out/made.txt")).should eq("made\n")
      File.exists?(File.join(directory, "escape.txt")).should be_false
    end
  end

  it "refuses network sockets and path metadata changes Landlock does not cover" do
    require_backend!("landlock")
    pending!("python3 is not installed") unless python?
    with_directory do |directory|
      File.write(File.join(directory, "mine.txt"), "x")
      code = <<-PY
        import os, socket
        for family in (socket.AF_INET, socket.AF_INET6):
            try:
                socket.socket(family, socket.SOCK_STREAM)
                print("socket")
            except OSError as error:
                print("refused", error.errno)
        try:
            os.chmod("#{directory}/mine.txt", 0o777)
            print("chmod")
        except OSError as error:
            print("refused", error.errno)
        a, b = socket.socketpair()
        print("socketpair")
        PY
      sandbox = landlock_sandbox(writable: [directory])

      result = sandbox.run("python3", "-c", code)

      result.stdout.lines.should eq(["refused 13", "refused 13", "refused 1", "socketpair"])
    end
  end

  it "stops a process that uses up its CPU time, and lowers its priority" do
    require_backend!("landlock")
    sandbox = landlock_sandbox(limits: {cpu_time: 1}, priority: :low)

    result = sandbox.run("cut -d' ' -f19 /proc/self/stat; while :; do :; done")

    result.stdout.should eq("10\n")
    result.limit_exceeded.should eq("cpu_time")
    result.success?.should be_false
  end

  it "passes a program and its arguments through unchanged" do
    require_backend!("landlock")
    result = landlock_sandbox.run("printf", "%s|", "a b", "$HOME", "'")

    result.stdout.should eq("a b|$HOME|'|")
    result.to_h["exit_code"].should eq(0)
  end
end

describe CrystalLLM::MXC do
  it "probes a backend once and remembers it" do
    first = CrystalLLM::MXC.availability(backend: :landlock)

    CrystalLLM::MXC.availability(backend: :landlock).should be(first)
    CrystalLLM::MXC.availability(backend: :landlock, refresh: true).should_not be(first)
    expect_raises(ArgumentError, /unknown backend/) { CrystalLLM::MXC.availability(backend: :docker) }
  end

  it "names the Bubblewrap line that kept a sandbox from starting" do
    error = CrystalLLM::MXC::StartupFailure.detect("exited early", "bwrap: setting up uid map: Permission denied\n")
      .as(CrystalLLM::MXC::UnsupportedError)

    error.message.should eq("Bubblewrap could not start the sandbox: bwrap: setting up uid map: Permission denied")
    error.remediation.not_nil!.should contain("Unprivileged user namespaces are blocked")
    CrystalLLM::MXC::StartupFailure.detect("exited early", "bwrap: Can't chdir to /x: No such file\n").not_nil!
      .remediation.should eq("Make the directory readable or writable in the sandbox")
    CrystalLLM::MXC::StartupFailure.detect(nil, "").should be_nil
  end

  it "runs a command with MXC.run and reports its chunks" do
    require_backend!("landlock")
    chunks = [] of CrystalLLM::MXC::Chunk

    result = CrystalLLM::MXC.run("echo out; echo err >&2", backend: :landlock, timeout: 10) { |chunk| chunks << chunk }

    chunks.select(&.stdout?).map(&.content).join.should eq("out\n")
    chunks.select(&.stderr?).map(&.content).join.should eq("err\n")
    {result.stdout, result.stderr, result.success?}.should eq({"out\n", "err\n", true})
  end
end
