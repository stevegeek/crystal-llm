# Crystal-only: the counterpart of lib/mxc/sandbox.rb in the mxc gem 0.4.1.
require "json"

module CrystalLLM
  module MXC
    # A sandbox policy: what a command may read, write and reach, and how
    # long it may run.
    #
    # Setters return the sandbox, so they chain, and nil resets a setting to
    # its default:
    #
    #     sandbox = CrystalLLM::MXC.sandbox
    #       .with_readable("app/skills")
    #       .with_writable("tmp")
    #       .with_timeout(30)
    #     sandbox.run("python3 app/skills/build.py")
    #     sandbox.run("python3", "app/skills/convert.py", filename)
    #
    # Subclasses declare the same settings at class level:
    #
    #     class SkillSandbox < CrystalLLM::MXC::Sandbox
    #       readable "app/skills"
    #       writable "tmp/skills"
    #       timeout 30
    #       limits cpu_time: 60, memory: 2_i64 * 1024**3
    #       priority :low
    #     end
    #
    # Divergences from mxc: an unknown option to `new`, a command given as an
    # Array, and a `run` without a command do not compile (mxc raises
    # ArgumentError). Backends, limits, and priorities are Strings.
    class Sandbox
      # :nodoc:
      BACKENDS = %w[auto bubblewrap landlock seatbelt process_container]
      # :nodoc:
      LANDLOCK_FALLBACK = /runs on Landlock instead/
      # :nodoc:
      OPTIONS = %w[readable writable denied libraries libraries_of network env directory timeout backend limits priority]
      # :nodoc:
      HOST_RESOLVER_SOCKETS = %w[/run/systemd/resolve]
      # :nodoc:
      MAX_TIMEOUT_MS = (2_i64 ** 32) - 1
      # :nodoc:
      LIMITS = %w[cpu_time memory processes]
      # :nodoc:
      PRIORITIES = {"normal" => nil, "low" => "low", "lowest" => "idle"}
      # :nodoc:
      MEGABYTE = 1024_i64 * 1024

      # Network access: false, true, or `{allow: [...]}` for an allow-list.
      alias Network = Bool | NamedTuple(allow: Array(String))

      # A resource limit: seconds of CPU time, bytes of memory, or a count of
      # processes.
      alias Limit = Float64 | Int64

      # The settings of a sandbox, or of a class's defaults.
      #
      # :nodoc:
      class Settings
        property readable = [] of String
        property writable = [] of String
        property denied = [] of String
        property? libraries : Bool = true
        property libraries_of = [] of String
        property env = {} of String => String
        property network : Network = false
        property directory : String? = nil
        property timeout : Float64? = nil
        property backend : String? = nil
        property limits = {} of String => Limit
        property priority : String? = nil

        def copy : Settings
          copy = dup
          copy.readable = readable.dup
          copy.writable = writable.dup
          copy.denied = denied.dup
          copy.libraries_of = libraries_of.dup
          copy.env = env.dup
          copy.limits = limits.dup
          copy
        end
      end

      @@defaults : Settings? = nil

      # :nodoc:
      def self.defaults : Settings
        @@defaults ||= Settings.new
      end

      macro inherited
        @@defaults : ::CrystalLLM::MXC::Sandbox::Settings? = nil

        # Names the class for `Configuration#sandbox`.
        ::CrystalLLM::Sandbox.register({{ @type.name.stringify }}, self)

        # :nodoc:
        def self.defaults : ::CrystalLLM::MXC::Sandbox::Settings
          @@defaults ||= {{ @type.superclass }}.defaults.copy
        end
      end

      private def self.configure(& : Sandbox ->) : Nil
        yield new(settings: defaults)
        nil
      end

      # Adds paths every instance can read.
      def self.readable(*paths : String | Path) : Nil
        configure(&.with_readable(*paths))
      end

      # Adds paths every instance can read and write.
      def self.writable(*paths : String | Path) : Nil
        configure(&.with_writable(*paths))
      end

      # Adds paths every instance hides, even inside readable or writable
      # paths.
      def self.denied(*paths : String | Path) : Nil
        configure(&.with_denied(*paths))
      end

      # Adds programs and libraries whose shared libraries every instance can
      # load.
      def self.libraries_of(*paths : String | Path) : Nil
        configure(&.with_libraries_of(*paths))
      end

      # Sets whether every instance can read the libraries its programs load.
      def self.libraries(enabled : Bool?) : Nil
        configure(&.with_libraries(enabled))
      end

      # Sets every instance's network access. Takes the same arguments as
      # `#with_network`.
      def self.network(enabled : Bool? = true, *, allow : Array(String)? = nil) : Nil
        configure(&.with_network(enabled, allow: allow))
      end

      # Adds environment variables for every instance.
      def self.env(variables : Hash | NamedTuple | Nil) : Nil
        configure(&.with_env(variables))
      end

      # Sets every instance's working directory.
      def self.directory(path : String | Path | Nil) : Nil
        configure(&.with_directory(path))
      end

      # Sets every instance's timeout in seconds.
      def self.timeout(seconds : Number?) : Nil
        configure(&.with_timeout(seconds))
      end

      # Sets every instance's backend.
      def self.backend(name : String | Symbol | Nil) : Nil
        configure(&.with_backend(name))
      end

      # Sets every instance's resource limits. Takes the same arguments as
      # `#with_limits`.
      def self.limits(**limits) : Nil
        configure(&.with_limits(**limits))
      end

      # Sets every instance's scheduling priority: "normal", "low", or
      # "lowest".
      def self.priority(level : String | Symbol | Nil) : Nil
        configure(&.with_priority(level))
      end

      # :nodoc:
      def self.backend_name(name : String | Symbol) : String
        backend = name.to_s
        return backend if BACKENDS.includes?(backend)

        raise ArgumentError.new("unknown backend :#{backend}, expected one of #{BACKENDS.map { |known| ":#{known}" }.join(", ")}")
      end

      # :nodoc:
      def self.duration(seconds : Number?) : Float64?
        return if seconds.nil?

        value = seconds.to_f64
        raise ArgumentError.new("timeout must be a positive number of seconds, got #{seconds.inspect}") unless value > 0

        value
      end

      @settings : Settings

      # Returns a new sandbox with the class's defaults, then applies
      # *options* through the matching setters: `readable:`, `writable:`,
      # `denied:`, `libraries:`, `libraries_of:`, `network:`, `env:`,
      # `directory:`, `timeout:`, `backend:`, `limits:`, and `priority:`.
      #
      #     CrystalLLM::MXC::Sandbox.new(readable: ["app/skills"], timeout: 30)
      #     CrystalLLM::MXC::Sandbox.new(limits: {cpu_time: 60, memory: 2_i64 * 1024**3}, priority: :low)
      def initialize(**options : **T) forall T
        {% for key in T.keys %}
          {% raise "unknown option: #{key}" unless OPTIONS.includes?(key.stringify) %}
        {% end %}
        @settings = self.class.defaults.copy
        {% for key in T.keys %}
          apply_{{ key.id }}(options[{{ key.symbolize }}])
        {% end %}
      end

      # :nodoc:
      def initialize(*, settings : Settings)
        @settings = settings
      end

      # Returns a copy with its own settings.
      def dup : self
        copy = super
        copy.replace_settings(@settings.copy)
        copy
      end

      protected def replace_settings(settings : Settings) : Nil
        @settings = settings
      end

      protected def settings : Settings
        @settings
      end

      # Returns the paths the command can read, as given.
      def readable : Array(String)
        @settings.readable.dup
      end

      # Returns the paths the command can read and write, as given.
      def writable : Array(String)
        @settings.writable.dup
      end

      # Returns the paths hidden from the command, as given.
      def denied : Array(String)
        @settings.denied.dup
      end

      # Returns the programs and libraries whose shared libraries the command
      # can load, as given.
      def libraries_of : Array(String)
        @settings.libraries_of.dup
      end

      # Returns true when the command can read the libraries its program
      # loads, the default.
      def libraries : Bool
        @settings.libraries?
      end

      # Returns the environment variables set for the command.
      def env : Hash(String, String)
        @settings.env.dup
      end

      # Returns the network access: false, true, or `{allow: [...]}`.
      def network : Network
        @settings.network
      end

      # Returns the working directory, or nil for the default.
      def directory : String?
        @settings.directory
      end

      # Returns the timeout in seconds, falling back to `MXC.config.timeout`.
      def timeout : Float64?
        @settings.timeout || MXC.config.timeout
      end

      # Returns the backend, falling back to `MXC.config.backend`.
      def backend : String
        @settings.backend || MXC.config.backend
      end

      # Returns the resource limits, such as `{"cpu_time" => 60.0, "memory" =>
      # 2147483648}`. A limit that is not set is absent.
      def limits : Hash(String, Limit)
        @settings.limits.dup
      end

      # Returns the scheduling priority: "normal", "low", or "lowest".
      def priority : String
        @settings.priority || "normal"
      end

      # Adds paths the command can read. Relative paths are expanded from the
      # current directory when the command runs. `with_readable(nil)` removes
      # them all.
      def with_readable(*paths : String | Path) : self
        add_paths(@settings.readable, paths.to_a)
      end

      # :ditto:
      def with_readable(paths : Array(String) | Array(Path) | Array(String | Path) | Nil) : self
        add_paths(@settings.readable, paths)
      end

      # Adds paths the command can read and write. A readable path inside a
      # writable one stays read-only.
      def with_writable(*paths : String | Path) : self
        add_paths(@settings.writable, paths.to_a)
      end

      # :ditto:
      def with_writable(paths : Array(String) | Array(Path) | Array(String | Path) | Nil) : self
        add_paths(@settings.writable, paths)
      end

      # Adds paths hidden from the command, even inside readable or writable
      # paths.
      def with_denied(*paths : String | Path) : self
        add_paths(@settings.denied, paths.to_a)
      end

      # :ditto:
      def with_denied(paths : Array(String) | Array(Path) | Array(String | Path) | Nil) : self
        add_paths(@settings.denied, paths)
      end

      # Adds programs and libraries whose shared libraries the command loads.
      # This grants something on macOS only, which is not ported; elsewhere
      # it is recorded and grants nothing, as in mxc.
      def with_libraries_of(*paths : String | Path) : self
        add_paths(@settings.libraries_of, paths.to_a)
      end

      # :ditto:
      def with_libraries_of(paths : Array(String) | Array(Path) | Array(String | Path) | Nil) : self
        add_paths(@settings.libraries_of, paths)
      end

      # Sets whether the command can read the shared libraries its program
      # loads (macOS). Nil resets it to true.
      def with_libraries(enabled : Bool?) : self
        @settings.libraries = enabled != false
        self
      end

      # Sets network access. The default, false, gives the command no network
      # at all; true allows any destination; `allow:` lists the hosts the
      # command may reach over HTTP and HTTPS. Only false runs here: see
      # `MXC`.
      def with_network(enabled : Bool? = true, *, allow : Array(String)? = nil) : self
        if allow
          raise ArgumentError.new("pass allow: or true/false, not both") unless enabled == true

          @settings.network = {allow: allow.dup}
        else
          @settings.network = enabled || false
        end
        self
      end

      # Adds environment variables for the command, which starts from a
      # minimal environment, not the parent's. Nil removes them all.
      def with_env(variables : Hash | NamedTuple | Nil) : self
        if variables.nil?
          @settings.env.clear
        else
          variables.each { |name, value| @settings.env[name.to_s] = value.to_s }
        end
        self
      end

      # Sets the directory the command starts in. The sandbox must be able
      # to read it. Without one, the command starts in `/`.
      def with_directory(path : String | Path | Nil) : self
        @settings.directory = path.try(&.to_s)
        self
      end

      # Sets the timeout in seconds.
      def with_timeout(seconds : Number?) : self
        @settings.timeout = Sandbox.duration(seconds)
        self
      end

      # Sets the backend: "auto" (Bubblewrap on Linux, falling back to
      # Landlock where Bubblewrap cannot create its namespaces),
      # "bubblewrap", "landlock", "seatbelt", or "process_container".
      def with_backend(name : String | Symbol | Nil) : self
        @settings.backend = name.try { |value| Sandbox.backend_name(value) }
        self
      end

      # Sets resource limits. `cpu_time:` is the CPU time each process may
      # use, in seconds (rounded up to whole seconds); `memory:` the memory
      # each process may allocate, in bytes (rounded up to whole megabytes);
      # `processes:` how many processes may run at once (Windows only). A
      # limit given as nil is removed.
      #
      #     sandbox.with_limits(cpu_time: 120, memory: 2_i64 * 1024**3)
      def with_limits(**limits) : self
        limits.each { |name, value| set_limit(name.to_s, value) }
        self
      end

      # Removes every limit, then sets those given.
      def with_limits(reset : Nil, **limits) : self
        @settings.limits.clear
        with_limits(**limits)
      end

      # Sets the scheduling priority of every process the command starts:
      # "normal" (the default), "low" (nice 10), or "lowest" (nice 19).
      def with_priority(level : String | Symbol | Nil) : self
        @settings.priority = level.try { |value| priority_name(value) }
        self
      end

      # Runs *command* and returns its Result once it finishes. Like
      # `Process.run` with `shell: true`, one String runs through `sh -c`;
      # two or more are a program and its arguments, each reaching the
      # program unchanged.
      #
      # With a block, yields each Chunk of output as it arrives.
      def run(*command : String) : Result
        run_command(command.to_a, nil)
      end

      # :ditto:
      def run(*command : String, &block : Chunk ->) : Result
        run_command(command.to_a, ->(chunk : Chunk) { block.call(chunk); nil })
      end

      # Runs *arguments*, the command `run` takes, calling *on_chunk* with
      # each Chunk of output. A subclass that runs commands its own way
      # overrides this.
      #
      # :nodoc:
      def run_command(arguments : Array(String), on_chunk : Proc(Chunk, Nil)?) : Result
        raise ArgumentError.new("no command given") if arguments.empty?

        outcome = Native.run(command_line(arguments), request, on_chunk)
        StartupFailure.check!(outcome.failure, outcome.stderr)
        Result.new(stdout: outcome.stdout, stderr: outcome.stderr, exit_code: outcome.exit_code,
          timed_out: outcome.timed_out, warnings: outcome.warnings, blocked: outcome.blocked,
          backend: resolved_backend(outcome), limit_exceeded: outcome.limit_exceeded)
      end

      # Returns true when this host can run this sandbox.
      def supported? : Bool
        availability.supported?
      end

      # Returns the Availability of this sandbox on this host, with the
      # reason and remediation when it cannot run.
      def availability : Availability
        problem = Preflight.problem(network: network, denied: denied, resources: resources, backend: backend)
        host = MXC.availability(backend: backend) unless problem
        problem ||= Preflight.problem(network: network, backend: "landlock") if host.try(&.runs_on) == "landlock"
        return host if host && !problem

        problem = problem.not_nil!
        Availability.new(backend: backend, supported: false, reason: problem.message, remediation: problem.remediation)
      end

      def inspect(io : IO) : Nil
        io << "#<" << self.class.name << " backend=" << backend.inspect << " network=" << network.inspect
        io << " readable=" << readable.inspect << " writable=" << writable.inspect << " timeout=" << timeout.inspect
        io << " limits=" << limits.inspect << " priority=" << priority.inspect if resources
        if libraries
          io << " libraries_of=" << libraries_of.inspect unless libraries_of.empty?
        else
          io << " libraries=false"
        end
        io << '>'
      end

      {% for name in %w[readable writable denied libraries_of] %}
        private def apply_{{ name.id }}(value : Array) : Nil
          with_{{ name.id }}(value.map(&.to_s))
        end

        private def apply_{{ name.id }}(value : String | Path | Nil) : Nil
          value.nil? ? with_{{ name.id }}(nil) : with_{{ name.id }}(value)
        end
      {% end %}

      private def apply_libraries(value : Bool?) : Nil
        with_libraries(value)
      end

      private def apply_network(value : NamedTuple) : Nil
        with_network(**value)
      end

      private def apply_network(value : Bool?) : Nil
        with_network(value)
      end

      private def apply_env(value) : Nil
        with_env(value)
      end

      private def apply_directory(value) : Nil
        with_directory(value)
      end

      private def apply_timeout(value) : Nil
        with_timeout(value)
      end

      private def apply_backend(value) : Nil
        with_backend(value)
      end

      private def apply_limits(value : NamedTuple) : Nil
        with_limits(**value)
      end

      private def apply_limits(value : Nil) : Nil
        with_limits(nil)
      end

      private def apply_priority(value) : Nil
        with_priority(value)
      end

      private def set_limit(name : String, value) : Nil
        unless LIMITS.includes?(name)
          raise ArgumentError.new("unknown limit :#{name}, expected one of #{LIMITS.map { |limit| ":#{limit}" }.join(", ")}")
        end
        return @settings.limits.delete(name) && nil if value.nil?

        amount = case name
                 when "processes" then value.as?(Int).try(&.to_i64)
                 when "cpu_time"  then value.as?(Number).try(&.to_f64)
                 else                  value.as?(Number).try(&.to_i64)
                 end
        raise ArgumentError.new("#{name} must be a positive number, got #{value.inspect}") unless amount && amount > 0

        @settings.limits[name] = name == "cpu_time" ? value.as(Number).to_f64 : value.as(Number).to_i64
      end

      private def priority_name(level : String | Symbol) : String
        name = level.to_s
        return name if PRIORITIES.has_key?(name)

        raise ArgumentError.new("unknown priority :#{name}, expected one of #{PRIORITIES.keys.map { |key| ":#{key}" }.join(", ")}")
      end

      private def add_paths(list : Array(String), paths : Array | Nil) : self
        paths.nil? ? list.clear : list.concat(paths.map(&.to_s))
        self
      end

      private def command_line(arguments : Array(String)) : String
        arguments.size == 1 ? arguments.first : ::Process.quote_posix(arguments)
      end

      private def resolved_backend(outcome : Native::Outcome) : String
        return backend unless backend == "auto"

        outcome.warnings.any?(&.matches?(LANDLOCK_FALLBACK)) ? "landlock" : outcome.backend
      end

      private def request : Native::Request
        readwrite = expand(writable)
        allow = (network = self.network).is_a?(NamedTuple) ? network[:allow] : nil
        Native::Request.new(
          readonly: expand(readable) - readwrite, readwrite: readwrite,
          denied: expand(denied) | hidden_resolver_sockets, environment: env,
          working_directory: directory.try { |path| File.expand_path(path, home: true) },
          timeout_ms: timeout.try { |seconds| {(seconds * 1000).ceil.to_i64, MAX_TIMEOUT_MS}.min },
          backend: backend, network: self.network == true, allow: allow, resources: resources)
      end

      # The resource limits as the native layer takes them, or nil when there
      # are none.
      #
      # :nodoc:
      def resources : Hash(String, Int64 | String)?
        limits = @settings.limits
        return if limits.empty? && priority == "normal"

        resources = {} of String => Int64 | String
        limits["cpu_time"]?.try { |seconds| resources["cpu_time_ms"] = (seconds.to_f64 * 1000).ceil.to_i64 }
        limits["memory"]?.try { |bytes| resources["memory_mb"] = -(-bytes.to_i64 // MEGABYTE) }
        limits["processes"]?.try { |count| resources["max_processes"] = count.to_i64 }
        PRIORITIES[priority]?.try { |level| resources["priority"] = level }
        resources
      end

      private def expand(paths : Array(String)) : Array(String)
        paths.map { |path| File.expand_path(path, home: true) }
      end

      private def hidden_resolver_sockets : Array(String)
        return [] of String if network == true

        HOST_RESOLVER_SOCKETS.select { |path| File.exists?(path) }
      end
    end
  end
end
