# ported from spec/ruby_llm/sandbox_spec.rb @ ruby_llm 2.2.3
#
# Not ported: the mxc version checks ("asks for mxc 0.4.1 or later ...",
# "builds an MXC::Sandbox with mxc 0.4.1 or later", "builds the runner
# without checking a version when mxc is not loaded", "runs an
# MXC::Sandbox from mxc before 0.4"), since MXC is ported in-tree; and
# "booting a Rails app". The chat of "runs on the configured backend" runs
# on the scripted provider (`ChatSpec.script`).
require "./spec_helper"
require "./support/fake_sandbox"
require "./support/chat_helpers"

class SandboxSpecReadOnlySandbox < CrystalLLM::MXC::Sandbox
  timeout 30
end

class SandboxSpecBubblewrapSandbox < CrystalLLM::MXC::Sandbox
  backend :bubblewrap
end

SANDBOX_SPEC_CHUNKS = [] of {String, String}

class SandboxSpecStreaming < CrystalLLM::MXC::Sandbox
  def run_command(arguments : Array(String), on_chunk : Proc(CrystalLLM::MXC::Chunk, Nil)?) : CrystalLLM::MXC::Result
    SANDBOX_SPEC_CHUNKS.each do |stream, content|
      on_chunk.try(&.call(CrystalLLM::MXC::Chunk.new(stream: stream, content: content)))
    end
    CrystalLLM::MXC::Result.new(stdout: "", stderr: "", exit_code: 0, timed_out: false, backend: "bubblewrap")
  end
end

class SandboxSpecGranting < CrystalLLM::MXC::Sandbox
  @granted = [] of String

  def with_libraries_of(paths : Array(String) | Array(Path) | Array(String | Path) | Nil) : self
    @granted.concat(paths.map(&.to_s)) if paths
    self
  end

  def run_command(arguments : Array(String), on_chunk : Proc(CrystalLLM::MXC::Chunk, Nil)?) : CrystalLLM::MXC::Result
    CrystalLLM::MXC::Result.new(stdout: @granted.join(" "), stderr: "", exit_code: 0, timed_out: false,
      backend: "bubblewrap")
  end
end

module SandboxSpecAdmin
  class FullDiskSandbox < FakeSandbox
  end

  class Sandbox < FakeSandbox
  end
end

private def run_lines(sandbox : CrystalLLM::Sandbox::Runner) : Array(String)
  lines = [] of String
  sandbox.run("ruby", timeout: 10) { |line| lines << line }
  lines
end

describe CrystalLLM::Sandbox do
  describe ".resolve" do
    it "returns nil when no sandbox is configured" do
      CrystalLLM::Sandbox.resolve(nil).should be_nil
    end

    it "runs an MXC::Sandbox class or instance with a fresh copy of its policy for each run" do
      from_class = CrystalLLM::Sandbox.resolve(SandboxSpecReadOnlySandbox).as(CrystalLLM::Sandbox::MXC)
      from_instance = CrystalLLM::Sandbox.resolve(SandboxSpecReadOnlySandbox.new.with_network(allow: ["pypi.org"]))
        .as(CrystalLLM::Sandbox::MXC)

      {from_class.timeout, from_class.network}.should eq({30.0, false})
      from_instance.network.should eq({allow: ["pypi.org"]})
      from_instance.isolated.network.should be_false
    end

    it "looks up a sandbox class by its name on each call" do
      CrystalLLM::Sandbox.resolve("SandboxSpecReadOnlySandbox").as(CrystalLLM::Sandbox::MXC).timeout.should eq(30.0)
      CrystalLLM::Sandbox.resolve("CrystalLLM::MXC::Sandbox").should be_a(CrystalLLM::Sandbox::MXC)
      CrystalLLM::Sandbox.resolve("FakeSandbox").should be_a(FakeSandbox)
      expect_raises(CrystalLLM::ConfigurationError, "The sandbox MissingSandbox is not defined") do
        CrystalLLM::Sandbox.resolve("MissingSandbox")
      end
    end

    it "yields the output of an MXC::Sandbox line by line, as text, keeping the streams apart" do
      SANDBOX_SPEC_CHUNKS.clear
      SANDBOX_SPEC_CHUNKS.concat([{"stdout", String.new(Bytes[0x63, 0x61, 0x66, 0xC3])}, {"stderr", "warn"},
                                  {"stdout", String.new(Bytes[0xA9, 0x0A, 0x62, 0x61, 0x64, 0x20, 0xFF, 0x0A])},
                                  {"stderr", "ing\n"}, {"stdout", "tail"}])

      lines = run_lines(CrystalLLM::Sandbox.resolve(SandboxSpecStreaming).not_nil!)

      lines.should eq(["café\n", "bad �\n", "warning\n", "tail"])
      lines.all?(&.valid_encoding?).should be_true
    end

    it "yields every line a chunk completes as soon as it arrives" do
      SANDBOX_SPEC_CHUNKS.clear
      SANDBOX_SPEC_CHUNKS.concat([{"stdout", "abc"}, {"stdout", "\nd\n"}, {"stderr", "e\n"}])

      run_lines(CrystalLLM::Sandbox.resolve(SandboxSpecStreaming).not_nil!).should eq(["abc\n", "d\n", "e\n"])
    end

    it "lets the runs of an MXC::Sandbox load the libraries of the binaries it is given" do
      runner = CrystalLLM::Sandbox.resolve(SandboxSpecGranting).not_nil!
        .with_libraries_of("psych.bundle").with_libraries_of("libruby.dylib")

      runner.run("ruby", timeout: 10).stdout.should eq("psych.bundle libruby.dylib")
      CrystalLLM::Sandbox.resolve(SandboxSpecGranting).not_nil!.run("ruby", timeout: 10).stdout.should eq("")
      runner.as(CrystalLLM::Sandbox::MXC).isolated.libraries.should eq(%w[psych.bundle libruby.dylib])
    end

    it "runs an MXC::Sandbox on the configured backend unless it names its own" do
      CrystalLLM::Sandbox.resolve(CrystalLLM::MXC::Sandbox).not_nil!.backend.should eq(CrystalLLM.config.sandbox_backend)
      CrystalLLM::Sandbox.resolve(CrystalLLM::MXC::Sandbox, backend: :bubblewrap).not_nil!.backend.should eq("bubblewrap")
      CrystalLLM::Sandbox.resolve(CrystalLLM::MXC::Sandbox, backend: :landlock).not_nil!.backend.should eq("landlock")
      CrystalLLM::Sandbox.resolve(CrystalLLM::MXC::Sandbox, backend: "landlock").as(CrystalLLM::Sandbox::MXC)
        .isolated.backend.should eq("landlock")
      CrystalLLM::Sandbox.resolve(SandboxSpecBubblewrapSandbox, backend: :landlock).not_nil!.backend
        .should eq("bubblewrap")
    end

    it "raises ConfigurationError for an unknown backend" do
      expect_raises(CrystalLLM::ConfigurationError, "config.sandbox_backend is :bubblewrap or :landlock, got :auto") do
        CrystalLLM::Sandbox.resolve(CrystalLLM::MXC::Sandbox, backend: :auto)
      end
    end

    it "says how to allow user namespaces, or opt in to Landlock, when Bubblewrap cannot start" do
      blocked = CrystalLLM::MXC::Availability.new(
        backend: :bubblewrap, supported: false,
        reason: "Bubblewrap could not start the sandbox: bwrap: setting up uid map: Permission denied",
        remediation: "Unprivileged user namespaces are blocked."
      )
      CrystalLLM::MXC.store_availability(:bubblewrap, blocked)
      begin
        runner = CrystalLLM::Sandbox.resolve(CrystalLLM::MXC::Sandbox.new(backend: :bubblewrap)).not_nil!

        runner.supported?.should be_false
        reason = runner.reason.not_nil!
        reason.should start_with("Bubblewrap could not start the sandbox: bwrap: setting up uid map")
        reason.should contain("AppArmor profile")
        reason.should contain("sudo sysctl -w kernel.apparmor_restrict_unprivileged_userns=0")
        reason.should contain("Or set config.sandbox_backend = :landlock")
      ensure
        CrystalLLM::MXC.store_availability(:bubblewrap, nil)
      end
    end

    it "returns any object answering supported? and run, and instantiates such a class" do
      sandbox = FakeSandbox.new

      CrystalLLM::Sandbox.resolve(sandbox).should be(sandbox)
      CrystalLLM::Sandbox.resolve(FakeSandbox).should be_a(FakeSandbox)
    end

    it "raises ConfigurationError for anything else" do
      expect_raises(CrystalLLM::ConfigurationError, /an MXC::Sandbox class or an object answering supported\? and run/) do
        CrystalLLM::Sandbox.resolve(:mxc)
      end
    end
  end

  describe ".name_for" do
    it "separates acronyms and digits from the following word" do
      CrystalLLM::Sandbox.name_for("Admin::HTTP2ReadOnlySandbox").should eq("http2_read_only")
      CrystalLLM::Sandbox.name_for("HTTPSandbox").should eq("http")
    end

    it "names a sandbox after its class, without the Sandbox suffix" do
      CrystalLLM::Sandbox.name_for(SandboxSpecAdmin::FullDiskSandbox).should eq("full_disk")
      CrystalLLM::Sandbox.name_for(SandboxSpecAdmin::FullDiskSandbox.new).should eq("full_disk")
      expect_raises(ArgumentError, /Name the sandbox/) { CrystalLLM::Sandbox.name_for(SandboxSpecAdmin::Sandbox) }
    end
  end

  describe ".verify" do
    it "passes without a sandbox or with one that runs here" do
      CrystalLLM::Sandbox.verify(nil)
      CrystalLLM::Sandbox.verify(FakeSandbox.new)
    end

    it "raises ConfigurationError with the sandbox's reason" do
      sandbox = FakeSandbox.new(supported: false)
      sandbox.reason = "Install bubblewrap."

      expect_raises(CrystalLLM::ConfigurationError,
        "The configured sandbox cannot run on this machine. Install bubblewrap.") do
        CrystalLLM::Sandbox.verify(sandbox)
      end
    end
  end

  describe "CrystalLLM.sandbox" do
    it "returns the configured sandbox" do
      sandbox = FakeSandbox.new
      CrystalLLM.config.sandbox = sandbox

      CrystalLLM.sandbox.should be(sandbox)
    end

    it "returns nil by default" do
      CrystalLLM.config.sandbox.should be_nil
      CrystalLLM.sandbox.should be_nil
    end

    it "runs on the configured backend" do
      CrystalLLM.config.sandbox = CrystalLLM::MXC::Sandbox.new(backend: :auto)
      CrystalLLM.config.sandbox_backend = "landlock"

      ChatSpec.script
      chat = CrystalLLM.context { |config| config.sandbox_backend = "bubblewrap" }.chat(model: "scripted-1")

      CrystalLLM.sandbox.not_nil!.backend.should eq({{ flag?(:linux) ? "landlock" : "auto" }})
      chat.with_code_execution.tools["run_code"].as(CrystalLLM::CodeExecution).sandbox.backend
        .should eq({{ flag?(:linux) ? "bubblewrap" : "auto" }})
    end
  end
end
