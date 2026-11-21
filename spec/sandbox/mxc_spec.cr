# ported from spec/ruby_llm/sandbox/mxc_spec.rb @ ruby_llm 2.2.3
#
# These examples start real sandboxes on CRYSTAL_LLM_SANDBOX_BACKEND
# (Bubblewrap unless it names another), and are pending where it cannot
# run. Not ported yet: the examples that run code through
# `Chat#with_code_execution` (Ruby, Python, JavaScript, LibreOffice, files,
# packages, escalations, progress), which wait on CodeExecution.
require "../spec_helper"
require "../support/fake_sandbox"
require "file_utils"

private def sandbox : CrystalLLM::Sandbox::Runner
  CrystalLLM::Sandbox.resolve(CrystalLLM::MXC::Sandbox, backend: SandboxBackend.name).not_nil!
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

describe CrystalLLM::Sandbox::MXC do
  it "runs here, on the configured backend" do
    SandboxBackend.require!

    sandbox.supported?.should be_true
    sandbox.reason.should be_nil
    sandbox.backend.should eq(SandboxBackend.name)
  end

  it "runs a command with the paths, directory, and environment it is given" do
    SandboxBackend.require!
    with_directory do |directory|
      result = sandbox.run(%(echo "$GREETING" > out.txt; cat out.txt), writable: [directory], directory: directory,
        env: {"GREETING" => "hello"}, timeout: 10)

      result.exit_code.should eq(0)
      result.stdout.should eq("hello\n")
      File.read(File.join(directory, "out.txt")).should eq("hello\n")
    end
  end

  it "yields each line of output as it arrives, and still returns all of it" do
    SandboxBackend.require!
    lines = [] of String
    command = %(printf "one\\ntw"; sleep 0.3; printf "o\\n"; echo oops >&2; printf end)
    result = sandbox.run(command, timeout: 10) { |line| lines << line }

    lines.sort.should eq(["end", "one\n", "oops\n", "two\n"])
    lines.first.should eq("one\n")
    result.stdout.should eq("one\ntwo\nend")
    result.exit_code.should eq(0)
  end

  it "cannot read the project or the home directory" do
    SandboxBackend.require!
    project = File.expand_path("../../shard.yml", __DIR__)
    home = Path.home.to_s
    code = %((cat #{Process.quote(project)} >/dev/null 2>&1 && echo readable) || echo unreadable; ) +
           %((ls #{Process.quote(home)} >/dev/null 2>&1 && echo listed) || echo hidden)

    output = sandbox.run(code, timeout: 10).stdout.lines

    File.exists?(project).should be_true
    output.should eq(%w[unreadable hidden])
  end

  it "has no network" do
    SandboxBackend.require!
    output = sandbox.run("curl -sS --max-time 5 https://example.com >/dev/null 2>&1; echo $?", timeout: 15).stdout

    output.strip.should_not eq("0")
  end

  it "stops a command that runs past its timeout" do
    SandboxBackend.require!
    result = CrystalLLM::Sandbox.resolve(CrystalLLM::MXC::Sandbox.new(timeout: 1), backend: SandboxBackend.name)
      .not_nil!.run("sleep 5", timeout: 1)

    result.timed_out?.should be_true
    result.exit_code.should be_nil
  end
end
