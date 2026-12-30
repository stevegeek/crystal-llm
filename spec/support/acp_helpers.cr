# Spec helpers for the local coding agents: the fixture agent
# (spec/fixtures/acp/agent.cr), built once, and executables put on the PATH
# under the agents' own names, where ruby_llm's specs stub `acp_command`.
require "digest/sha256"
require "file_utils"
require "../../src/crystal_llm/support/process_group"

module ACPSpec
  SOURCE = File.expand_path("../fixtures/acp/agent.cr", __DIR__)

  @@binary : String? = nil

  # The path of the built fixture agent. Built into the temporary directory,
  # keyed by the source's digest, so concurrent runs share one build.
  def self.agent : String
    @@binary ||= begin
      digest = Digest::SHA256.hexdigest(File.read(SOURCE))[0, 16]
      path = File.join(Dir.tempdir, "crystal_llm_acp_spec_agent_#{digest}")
      build(path) unless File.exists?(path)
      path
    end
  end

  private def self.build(path : String) : Nil
    partial = "#{path}.#{Process.pid}.#{Random.rand(1_000_000)}"
    error = IO::Memory.new
    status = Process.run("crystal", ["build", SOURCE, "-o", partial], output: error, error: error)
    raise "Could not build the ACP fixture agent:\n#{error}" unless status.success?

    File.rename(partial, path)
  end

  # Runs the block with the fixture agent on the PATH as *name*, playing
  # *scenario*.
  def self.with_agent(name : String, scenario : String? = nil, &)
    CrystalLLM::Support::ProcessGroup.in_directory("acp-spec-") do |dir|
      # Not a shell script: a shell adds to the environment the agent checks.
      File.symlink(agent, File.join(dir, name))
      File.write(File.join(dir, "scenario"), scenario.to_s)
      with_path("#{dir}:#{ENV["PATH"]}") { yield }
    end
  end

  # Runs the block with a shell script on the PATH as *name*. Yields the
  # directory it is in.
  def self.with_command(name : String, script : String, &)
    CrystalLLM::Support::ProcessGroup.in_directory("acp-spec-") do |dir|
      path = File.join(dir, name)
      File.write(path, "#!/bin/sh\n#{script}\n", perm: 0o755)
      with_path("#{dir}:#{ENV["PATH"]}") { yield dir }
    end
  end

  def self.with_path(path : String, &)
    original = ENV["PATH"]
    ENV["PATH"] = path
    begin
      yield
    ensure
      ENV["PATH"] = original
    end
  end
end
