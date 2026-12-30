# ported from lib/ruby_llm/sandbox/mxc.rb @ ruby_llm 2.3.0
module CrystalLLM
  module Sandbox
    # Runs commands with an `MXC::Sandbox` class or instance: Bubblewrap on
    # Linux, unless `Configuration#sandbox_backend` or the sandbox asks for
    # Landlock. Each run starts from a fresh copy of the sandbox's policy and
    # adds only what CrystalLLM passes for that run.
    #
    # Divergence from ruby_llm: there is no mxc version to check, since MXC
    # is ported in-tree.
    #
    # :nodoc:
    class MXC < Runner
      DOCS                   = "https://rubyllm.com/sandboxes/#running-on-landlock"
      NAMESPACES             = /namespace/i
      BUBBLEWRAP_REMEDIATION = "Allow unprivileged user namespaces for Bubblewrap: on Ubuntu 23.10 and later, including 24.04, " \
                               "give bwrap an AppArmor profile that allows userns, or, host-wide and weaker, run " \
                               "sudo sysctl -w kernel.apparmor_restrict_unprivileged_userns=0; on kernels with " \
                               "kernel.unprivileged_userns_clone, set it to 1. In Docker, run with a seccomp profile that allows " \
                               "namespaces: https://crmne.github.io/mxc/running-in-docker/. " \
                               "See https://rubyllm.com/sandboxes/#running-on-linux"
      LANDLOCK_OPT_IN = "Or set config.sandbox_backend = :landlock to run on Landlock, which isolates less " \
                        "and has no network access: #{DOCS}"

      alias Policy = CrystalLLM::MXC::Sandbox | CrystalLLM::MXC::Sandbox.class

      getter policy : Policy
      getter libraries : Array(String)

      def initialize(@policy : Policy, *, backend : String = "bubblewrap", @libraries : Array(String) = [] of String)
        @backend = backend
      end

      # A runner for an MXC::Sandbox is built from the sandbox, with
      # `Sandbox.resolve`.
      def self.build : Runner
        raise ConfigurationError.new("Give the MXC::Sandbox itself as the sandbox")
      end

      def supported? : Bool
        sandbox.supported?
      end

      def reason : String?
        current = sandbox
        availability = current.availability
        return if availability.supported?

        ([availability.reason] + remediation(current.backend, availability)).compact.join(" ")
      end

      def backend : String?
        sandbox.backend
      end

      def readable : Array(String)?
        sandbox.readable
      end

      def writable : Array(String)?
        sandbox.writable
      end

      def network : CrystalLLM::MXC::Sandbox::Network?
        sandbox.network
      end

      def directory : String?
        sandbox.directory
      end

      def timeout : Float64?
        sandbox.timeout
      end

      def limits : Hash(String, CrystalLLM::MXC::Sandbox::Limit)
        sandbox.limits
      end

      # Returns a runner for a sandbox with none of this one's access, on the
      # same backend, for CrystalLLM's own package installs.
      def isolated : MXC
        MXC.new(CrystalLLM::MXC::Sandbox.new(backend: sandbox.backend), backend: @backend, libraries: @libraries)
      end

      # Returns a runner whose commands may load the libraries *binaries*
      # link, such as an interpreter's extensions.
      def with_libraries_of(binaries : Array(String)) : Runner
        MXC.new(@policy, backend: @backend, libraries: @libraries + binaries)
      end

      def run(command : Array(String), *, timeout : Float64, readable : Array(String), writable : Array(String),
              denied : Array(String), directory : String?, env : Hash(String, String),
              network : Network?, on_line : Proc(String, Nil)?) : Result
        run = sandbox.with_readable(readable).with_writable(writable).with_denied(denied).with_timeout(timeout)
        run.with_directory(directory) if run.directory.nil? && directory
        run.with_env(env.reject { |name, _| run.env.has_key?(name) })
        apply_network(run, network)
        run.with_libraries_of(@libraries)
        run = Sandbox::Landlock.policy(run) if run.backend == "landlock"
        on_line ? run_by_line(run, command, on_line) : run.run_command(command, nil)
      end

      def inspect(io : IO) : Nil
        io << "#<CrystalLLM::Sandbox::MXC " << sandbox.inspect << '>'
      end

      private def run_by_line(run : CrystalLLM::MXC::Sandbox, command : Array(String),
                              on_line : Proc(String, Nil)) : Result
        pending = {} of String => IO::Memory
        result = run.run_command(command, ->(chunk : CrystalLLM::MXC::Chunk) do
          buffer = pending[chunk.stream] ||= IO::Memory.new
          scanned = buffer.size
          buffer.write(chunk.content.to_slice)
          bytes = buffer.to_slice
          start = 0
          while newline = bytes.index('\n'.ord.to_u8, {scanned, start}.max)
            on_line.call(text(bytes[start, newline - start + 1]))
            start = newline + 1
            scanned = start
          end
          rest = bytes[start, bytes.size - start].dup
          buffer.clear
          buffer.write(rest)
          nil
        end)
        pending.each_value { |rest| on_line.call(text(rest.to_slice)) unless rest.size.zero? }
        result
      end

      private def text(bytes : Bytes) : String
        String.new(bytes).scrub
      end

      private def sandbox : CrystalLLM::MXC::Sandbox
        policy = @policy
        sandbox = policy.is_a?(CrystalLLM::MXC::Sandbox) ? policy.dup : policy.new
        sandbox.backend == "auto" && linux? ? sandbox.with_backend(@backend) : sandbox
      end

      private def remediation(backend : String, availability : CrystalLLM::MXC::Availability) : Array(String?)
        return [availability.remediation] of String? unless backend == "bubblewrap"

        namespaces = [availability.reason, availability.remediation].join(" ").matches?(NAMESPACES)
        [namespaces ? BUBBLEWRAP_REMEDIATION : availability.remediation, LANDLOCK_OPT_IN] of String?
      end

      private def linux? : Bool
        {{ flag?(:linux) }}
      end

      private def apply_network(run : CrystalLLM::MXC::Sandbox, network : Network?) : Nil
        case network
        in Nil        then nil
        in NamedTuple then run.with_network(**network)
        in Bool       then run.with_network(network)
        end
      end
    end
  end
end
