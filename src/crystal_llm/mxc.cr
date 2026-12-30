# Crystal-only: the in-tree counterpart of the mxc gem 0.4.1 (lib/mxc.rb and
# lib/mxc/*.rb) that ruby_llm 2.3.0's Sandbox runs commands with, and of the
# Linux backends of the MXC SDK it binds (Bubblewrap and Landlock).
require "./mxc/error"
require "./mxc/configuration"
require "./mxc/chunk"
require "./mxc/result"
require "./mxc/availability"
require "./mxc/preflight"
require "./mxc/startup_failure"
require "./mxc/native"
require "./mxc/sandbox"

module CrystalLLM
  # Runs commands in OS sandboxes, as the mxc gem does:
  #
  #     result = CrystalLLM::MXC.run("python3 build.py", readable: ["app/skills"], writable: ["tmp/out"], timeout: 30)
  #     result.stdout
  #
  # On Linux a sandbox runs on Bubblewrap, which gives each run its own
  # user, PID, IPC, UTS, and network namespaces, or on Landlock, which
  # restricts the files a run may open and, with a seccomp filter, the
  # sockets it may create. `"auto"` runs on Bubblewrap, and on Landlock
  # where Bubblewrap cannot create its namespaces.
  #
  # Divergences from mxc (see PORTING.md, "Sandbox"):
  # - Linux only. Seatbelt (macOS) and process containers (Windows) are not
  #   ported: elsewhere a sandbox is unsupported, and says why.
  # - No `MXC.spawn` or `MXC::Process` (interactive runs with a standard
  #   input), and no `MXC.backends`; `supports?` answers for the limits
  #   and the network.
  # - Result#cpu_time is nil: Crystal's runtime reaps child processes
  #   itself, so their resource usage cannot be read.
  module MXC
    # :nodoc:
    RESOURCE_CAPABILITIES = {
      "cpu_time_limit" => {"cpu_time_ms" => 1_i64}, "memory_limit" => {"memory_mb" => 1_i64},
      "process_limit" => {"max_processes" => 1_i64}, "priority" => {"priority" => "low"},
    }

    @@config : Configuration?
    @@availability = {} of String => Availability
    @@availability_lock = Mutex.new

    # Returns the global Configuration.
    def self.config : Configuration
      @@config ||= Configuration.new
    end

    # :nodoc:
    def self.config=(config : Configuration?) : Nil
      @@config = config
    end

    # Yields the global Configuration to change the defaults every sandbox
    # starts from.
    #
    #     CrystalLLM::MXC.configure do |config|
    #       config.timeout = 60
    #     end
    def self.configure(& : Configuration ->) : Nil
      yield config
    end

    # Returns a new Sandbox, configured with the same keywords as
    # `Sandbox.new`.
    def self.sandbox(**options) : Sandbox
      Sandbox.new(**options)
    end

    # Runs *command* in a new sandbox and returns its Result. Takes the
    # command the same way as `Sandbox#run`, one String for the shell or a
    # program and its arguments, and the same keywords as `Sandbox.new`. A
    # block receives each Chunk of output as it arrives.
    def self.run(*command : String, **options) : Result
      sandbox(**options).run(*command)
    end

    # :ditto:
    def self.run(*command : String, **options, &block : Chunk ->) : Result
      sandbox(**options).run(*command, &block)
    end

    # Returns true when this host can start a sandbox with *backend*. The
    # answer comes from starting one real sandbox, once per backend and
    # process.
    def self.supported?(backend : String | Symbol = config.backend) : Bool
      availability(backend: backend).supported?
    end

    # Returns the Availability of *backend* on this host, with the reason
    # and remediation when it is unsupported. Pass `refresh: true` to probe
    # the host again.
    def self.availability(backend : String | Symbol = config.backend, refresh : Bool = false) : Availability
      name = Sandbox.backend_name(backend)
      @@availability_lock.synchronize do
        @@availability.delete(name) if refresh
        @@availability[name] ||= Availability.probe(name)
      end
    end

    # Replaces the Availability `availability` answers for *backend*, or
    # forgets it with nil.
    #
    # :nodoc:
    def self.store_availability(backend : String | Symbol, availability : Availability?) : Nil
      name = Sandbox.backend_name(backend)
      @@availability_lock.synchronize do
        availability ? (@@availability[name] = availability) : @@availability.delete(name)
      end
    end

    # Returns true when this host supports *capability* with the configured
    # backend: "network" for unrestricted network access, "network_policy"
    # for host allow-lists, and "cpu_time_limit", "memory_limit",
    # "process_limit", and "priority" for the matching `Sandbox#with_limits`
    # and `Sandbox#with_priority` settings.
    def self.supports?(capability : String | Symbol) : Bool
      return false unless supported?

      runs_on = availability.runs_on || config.backend
      case name = capability.to_s
      when "network"        then Preflight.problem(network: true, backend: runs_on).nil?
      when "network_policy" then Preflight.problem(network: {allow: [] of String}, backend: runs_on).nil? && proxy_enforcement?
      else
        resources = RESOURCE_CAPABILITIES[name]?
        resources ? Preflight.resource_problem(resources).nil? : false
      end
    end

    # Whether a backend this configuration may use can confine a sandbox to
    # its allow-list proxy: on Linux, Bubblewrap with what its private
    # network needs.
    private def self.proxy_enforcement? : Bool
      return true unless Preflight.linux?
      return false unless config.backend.in?("auto", "bubblewrap")

      Bubblewrap.probe!
      ProxyNetwork.probe_dependencies!(ProxyNetwork::Use::ProxyOnlyEgress)
      true
    rescue Error
      false
    end
  end
end
