# ported from spec/support/fake_sandbox.rb and spec/support/sandbox_backend.rb @ ruby_llm 2.2.3
#
# FakeSandbox records each run and answers with a handler, so specs can
# check what code execution asks a sandbox to do without starting one.
# Given *output*, it yields those lines, one by one, to a run that asks for
# its output as it arrives. Each run records the binaries
# `with_libraries_of` named.
class FakeSandbox < CrystalLLM::Sandbox::Runner
  class Result
    include CrystalLLM::Sandbox::Result

    getter stdout : String
    getter stderr : String
    getter exit_code : Int32?
    getter blocked : Array(String)
    getter cpu_time : Float64?
    getter limit_exceeded : String?

    def initialize(*, @stdout = "", @stderr = "", @exit_code : Int32? = 0, @timed_out = false,
                   @blocked = [] of String, @cpu_time : Float64? = nil, @limit_exceeded : String? = nil)
    end

    def timed_out? : Bool
      @timed_out
    end
  end

  # One run, as the sandbox received it.
  record Run, command : Array(String), readable : Array(String), writable : Array(String),
    denied : Array(String), network : CrystalLLM::Sandbox::Network?, timeout : Float64, directory : String?,
    env : Hash(String, String), streamed : Bool, libraries : Array(String)

  alias Handler = Proc(Run, CrystalLLM::Sandbox::Result)

  def self.result(**options) : Result
    Result.new(**options)
  end

  getter runs = [] of Run
  getter timeout : Float64?
  getter network : CrystalLLM::MXC::Sandbox::Network?
  getter directory : String?
  getter readable : Array(String)?
  getter writable : Array(String)?
  getter limits : Hash(String, CrystalLLM::MXC::Sandbox::Limit)
  getter libraries = [] of String
  property reason : String? = nil

  def initialize(*, @supported : Bool = true, @missing = [] of String, @timeout : Float64? = nil,
                 @network : CrystalLLM::MXC::Sandbox::Network? = false, @directory : String? = nil,
                 @readable : Array(String)? = [] of String, @writable : Array(String)? = [] of String,
                 @limits = {} of String => CrystalLLM::MXC::Sandbox::Limit, @output = [] of String,
                 @handler : Handler? = nil)
    @lock = Mutex.new
  end

  def with_libraries_of(*binaries : String) : CrystalLLM::Sandbox::Runner
    @libraries = binaries.to_a
    self
  end

  def supported? : Bool
    @supported
  end

  def run(command : Array(String), *, timeout : Float64, readable : Array(String), writable : Array(String),
          denied : Array(String), directory : String?, env : Hash(String, String),
          network : CrystalLLM::Sandbox::Network?, on_line : Proc(String, Nil)?) : CrystalLLM::Sandbox::Result
    run = Run.new(command, readable, writable, denied, network, timeout, directory, env, !on_line.nil?, libraries)
    @lock.synchronize { @runs << run }
    @output.each { |line| on_line.try(&.call(line)) } unless check?(command)
    return Result.new(stderr: "#{command.first}: not found", exit_code: 127) if @missing.includes?(command.first)

    handler = @handler
    handler && !check?(command) ? handler.call(run) : Result.new
  end

  def check?(command : Array(String)) : Bool
    command.size == 3 && ["exit", "pass", "exit 0", "0"].includes?(command.last)
  end

  def code_runs : Array(Run)
    runs.select(&.command.last.matches?(/main\.(rb|py|sh)\z/))
  end
end

# The backend the sandbox specs run on: Bubblewrap unless
# CRYSTAL_LLM_SANDBOX_BACKEND names another. With
# CRYSTAL_LLM_REQUIRE_SANDBOX=true, a sandbox that cannot run fails the
# specs instead of leaving them pending.
module SandboxBackend
  def self.name : String
    ENV.fetch("CRYSTAL_LLM_SANDBOX_BACKEND", "bubblewrap")
  end

  def self.landlock? : Bool
    name == "landlock"
  end

  # Why the configured backend cannot run here, or nil when it can.
  def self.unsupported_reason : String?
    sandbox = CrystalLLM::Sandbox.resolve(CrystalLLM::MXC::Sandbox, backend: name).not_nil!
    return if sandbox.supported?

    reason = "The #{name} sandbox cannot run here: #{sandbox.reason}"
    raise reason if ENV["CRYSTAL_LLM_REQUIRE_SANDBOX"]? == "true"

    reason
  end

  # Marks the running example pending, with the reason, unless the
  # configured backend can run here.
  def self.require! : Nil
    reason = unsupported_reason
    pending!(reason) if reason
  end
end
