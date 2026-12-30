# ported from spec/support/unsandboxed_runner.rb @ ruby_llm 2.3.0
#
# Runs each command for real, with no sandbox around it, so specs can check
# what programs do on machines that cannot start one. Like CrystalLLM's own
# sandboxes, it stops the command when its fiber is cancelled.
class UnsandboxedRunner < CrystalLLM::Sandbox::Runner
  property timeout : Float64?
  # Raised instead of running anything, once set.
  property failure : Exception?

  def initialize(@timeout : Float64? = nil)
  end

  def supported? : Bool
    true
  end

  def run(command : Array(String), *, timeout : Float64, readable : Array(String), writable : Array(String),
          denied : Array(String), directory : String?, env : Hash(String, String),
          network : CrystalLLM::Sandbox::Network?, on_line : Proc(String, Nil)?) : CrystalLLM::Sandbox::Result
    @failure.try { |failure| raise failure }

    process = Process.new(command.first, command[1..], env: env, chdir: directory, output: :pipe, error: :pipe)
    outputs = {process.output, process.error}.map { |pipe| read(pipe, on_line) }
    exits = Channel(Process::Status).new(1)
    spawn { exits.send(process.wait) }
    status = wait(exits, Time.instant + timeout.seconds)
    if status.nil?
      process.signal(:kill)
      timed_out = true
      status = exits.receive
    end
    FakeSandbox.result(stdout: outputs[0].receive, stderr: outputs[1].receive, exit_code: status.exit_code?,
      timed_out: timed_out || false)
  rescue error : CrystalLLM::CancelledError
    if process && status.nil?
      process.signal(:kill)
      exits.try(&.receive)
    end
    raise error
  end

  private def wait(exits : Channel(Process::Status), deadline : Time::Instant) : Process::Status?
    until Time.instant >= deadline
      CrystalLLM::Support::Cancellation.check
      select
      when status = exits.receive
        return status
      when timeout(20.milliseconds)
      end
    end
  end

  private def read(pipe : IO, on_line : Proc(String, Nil)?) : Channel(String)
    text = Channel(String).new(1)
    spawn do
      read = String.build do |io|
        while line = pipe.gets(chomp: false)
          io << line
          on_line.try(&.call(line))
        end
      end
      text.send(read)
    end
    text
  end
end
