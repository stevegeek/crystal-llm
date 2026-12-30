# ported from lib/ruby_llm/sandbox.rb @ ruby_llm 2.3.0

module CrystalLLM
  # A sandbox runs commands CrystalLLM did not write, such as the code a
  # model sends to `Chat#with_code_execution`, and holds the whole policy for
  # them: what they may read and write, which hosts they reach, where they
  # start, and how long they run. Define one as an `MXC::Sandbox` class:
  #
  #     class ReadOnlySandbox < CrystalLLM::MXC::Sandbox
  #       timeout 120
  #     end
  #
  #     class WorkspaceSandbox < CrystalLLM::MXC::Sandbox
  #       directory "storage/workspace"
  #       writable "storage/workspace"
  #       timeout 300
  #     end
  #
  #     CrystalLLM.configure do |config|
  #       config.sandbox = "ReadOnlySandbox"
  #     end
  #
  # A String names the class and is looked up whenever a chat needs it.
  #
  # A sandbox may be an `MXC::Sandbox` class or instance, or a `Runner`
  # subclass or instance, which answers `supported?` and `run`:
  #
  #     class RemoteSandbox < CrystalLLM::Sandbox::Runner
  #       def supported? : Bool
  #         true
  #       end
  #
  #       def run(command : Array(String), *, timeout : Float64, readable : Array(String),
  #               writable : Array(String), denied : Array(String), directory : String?,
  #               env : Hash(String, String), network : CrystalLLM::Sandbox::Network?,
  #               on_line : Proc(String, Nil)?) : CrystalLLM::Sandbox::Result
  #         # Runs *command* and returns a Sandbox::Result
  #       end
  #     end
  #
  # `run` takes the command as `Process.run` does with `shell: true` for one
  # String, or a program and its arguments. The keywords are what CrystalLLM
  # adds to the sandbox's own policy for one run: *readable* and *writable*
  # paths holding the run's files, *denied* paths it must not see, even
  # inside readable ones, the *directory* to start in when the sandbox has
  # none of its own, and *env*, the environment the run's languages and
  # packages need. *timeout* is the sandbox's own, or 120 seconds when it
  # answers `timeout` with nil. *network* is nil for the sandbox's own
  # access; CrystalLLM passes `{allow: [...]}` only to install declared
  # packages from their registries. With *on_line*, `run` may call it with
  # each line of output as it arrives, from standard output and standard
  # error, and code execution reports the lines as progress; a sandbox may
  # ignore it. The result may also answer `blocked`, the hosts the network
  # policy refused. A sandbox may answer `reason`, which CrystalLLM adds to
  # the error it raises when `supported?` is false, and `with_libraries_of`,
  # taking paths and returning a sandbox whose runs may load the libraries
  # those files link. It may also answer `readable`, `writable`, `network`,
  # `directory`, and `timeout`, which describe it to the model and to the
  # person approving an escalation.
  #
  # Divergences from ruby_llm:
  # - "Any object answering supported? and run" is a `Runner` subclass, whose
  #   optional members answer nil (or, for `with_libraries_of`, the runner
  #   itself) unless it overrides them. `with_libraries_of` takes the paths
  #   as an Array, since Crystal cannot splat one known only at run time;
  #   `with_libraries_of(*paths)` calls that form. A Runner class given as a sandbox is
  #   built with `Runner.build`, which calls `new` without arguments.
  # - A String names a class that is registered under its full name, as
  #   every `MXC::Sandbox` and `Runner` subclass is when it is defined
  #   (ruby_llm looks the constant up).
  # - The mxc gem is `CrystalLLM::MXC`, ported in-tree (see `MXC`).
  module Sandbox
    # Seconds a run may take when the sandbox sets no timeout.
    DEFAULT_TIMEOUT = 120

    # The values `Configuration#sandbox_backend` accepts.
    BACKENDS = %w[bubblewrap landlock]

    # The network a run may reach, beyond the sandbox's own: nil, or
    # `{allow: [...]}`.
    alias Network = CrystalLLM::MXC::Sandbox::Network

    # What `Configuration#sandbox` holds.
    alias Value = Runner | Runner.class | CrystalLLM::MXC::Sandbox | CrystalLLM::MXC::Sandbox.class | String | Nil

    # What a run returns: `stdout`, `stderr`, `exit_code`, `timed_out?`, and
    # optionally `blocked`, `cpu_time`, and `limit_exceeded`.
    module Result
      abstract def stdout : String
      abstract def stderr : String
      abstract def exit_code : Int32?
      abstract def timed_out? : Bool

      # Returns the hosts the network policy refused.
      def blocked : Array(String)
        [] of String
      end

      # Returns the CPU time the run used, in seconds, or nil.
      def cpu_time : Float64?
        nil
      end

      # Returns the limit the run ran into, or nil.
      def limit_exceeded : String?
        nil
      end
    end

    # A sandbox other than an `MXC::Sandbox`: anything that answers
    # `supported?` and `run`.
    abstract class Runner
      macro inherited
        ::CrystalLLM::Sandbox.register({{ @type.name.stringify }}, self)

        # Builds the sandbox this class stands for when it is given as one:
        # an instance made with `new` and no arguments. A Runner that needs
        # arguments overrides it.
        def self.build : ::CrystalLLM::Sandbox::Runner
          new
        end
      end

      # :nodoc:
      def self.build : Runner
        raise ConfigurationError.new("#{self} is abstract")
      end

      # Returns true when the sandbox can run on this machine.
      abstract def supported? : Bool

      # Runs *command* with what CrystalLLM adds to the sandbox's policy for
      # one run, calling *on_line* with each line of output when it is given.
      abstract def run(command : Array(String), *, timeout : Float64, readable : Array(String),
                       writable : Array(String), denied : Array(String), directory : String?,
                       env : Hash(String, String), network : Network?, on_line : Proc(String, Nil)?) : Result

      # Runs *command*, a program and its arguments or one String for the
      # shell.
      def run(*command : String, timeout : Number, readable : Array(String) = [] of String,
              writable : Array(String) = [] of String, denied : Array(String) = [] of String,
              directory : String? = nil, env : Hash(String, String) = {} of String => String,
              network : Network? = nil) : Result
        run(command.to_a, timeout: timeout.to_f64, readable: readable, writable: writable, denied: denied,
          directory: directory, env: env, network: network, on_line: nil)
      end

      # :ditto:
      def run(*command : String, timeout : Number, readable : Array(String) = [] of String,
              writable : Array(String) = [] of String, denied : Array(String) = [] of String,
              directory : String? = nil, env : Hash(String, String) = {} of String => String,
              network : Network? = nil, &block : String ->) : Result
        run(command.to_a, timeout: timeout.to_f64, readable: readable, writable: writable, denied: denied,
          directory: directory, env: env, network: network, on_line: ->(line : String) { block.call(line); nil })
      end

      # Why the sandbox cannot run here, or nil.
      def reason : String?
        nil
      end

      # A sandbox whose runs may load the libraries *binaries* link. This one
      # grants nothing more. A runner that can grant them overrides this
      # form, which code execution calls with the libraries of its Ruby.
      def with_libraries_of(binaries : Array(String)) : Runner
        self
      end

      # :ditto:
      def with_libraries_of(*binaries : String) : Runner
        with_libraries_of(binaries.to_a)
      end

      # Returns the paths every run can read, or nil when it does not say.
      def readable : Array(String)?
        nil
      end

      # Returns the paths every run can write, or nil when it does not say.
      def writable : Array(String)?
        nil
      end

      # Returns the sandbox's own network access, or nil when it does not say.
      def network : CrystalLLM::MXC::Sandbox::Network?
        nil
      end

      # Returns the directory runs start in, or nil.
      def directory : String?
        nil
      end

      # Returns the sandbox's own timeout in seconds, or nil.
      def timeout : Float64?
        nil
      end

      # Returns the backend the sandbox runs on, or nil when it does not say.
      def backend : String?
        nil
      end

      # Returns the sandbox's resource limits.
      def limits : Hash(String, CrystalLLM::MXC::Sandbox::Limit)
        {} of String => CrystalLLM::MXC::Sandbox::Limit
      end
    end

    @@registry = {} of String => Runner.class | CrystalLLM::MXC::Sandbox.class

    # Registers *klass* under *name*, for `config.sandbox = name`.
    #
    # :nodoc:
    def self.register(name : String, klass : Runner.class | CrystalLLM::MXC::Sandbox.class) : Nil
      @@registry[name] = klass
    end

    # Returns a runner for the sandbox *value* describes, or nil for none. A
    # String names the sandbox class, looked up on each call. An
    # `MXC::Sandbox` runs on *backend* on Linux unless it names its own.
    #
    # Raises ConfigurationError for a value that is not a sandbox, or for a
    # backend other than those in BACKENDS.
    #
    # :nodoc:
    def self.resolve(value : Value, backend : String | Symbol = CrystalLLM.config.sandbox_backend) : Runner?
      case value
      in Nil    then nil
      in String then resolve_class(constant(value), backend)
      in CrystalLLM::MXC::Sandbox, CrystalLLM::MXC::Sandbox.class
        Sandbox::MXC.new(value, backend: backend_name(backend))
      in Runner       then value
      in Runner.class then value.build
      end
    end

    # The class a String names, resolved without calling `resolve` again:
    # the compiler can lose the MXC runner from the type of a `resolve` that
    # calls itself.
    private def self.resolve_class(klass : Runner.class | CrystalLLM::MXC::Sandbox.class,
                                   backend : String | Symbol) : Runner
      if klass.is_a?(CrystalLLM::MXC::Sandbox.class)
        Sandbox::MXC.new(klass, backend: backend_name(backend))
      else
        klass.build
      end
    end

    # :ditto:
    def self.resolve(value, backend : String | Symbol = CrystalLLM.config.sandbox_backend) : Runner?
      # An MXC::Sandbox class held in a union with its subclasses can reach
      # this overload, which its restriction above does not match.
      return resolve_class(value, backend) if value.is_a?(CrystalLLM::MXC::Sandbox.class)

      raise ConfigurationError.new(
        "A sandbox is an MXC::Sandbox class or an object answering supported? and run, got #{value.inspect}")
    end

    # Returns the name the model uses for *value*: its class name without a
    # `Sandbox` suffix, in snake case, so WorkspaceSandbox is "workspace".
    #
    # Raises ArgumentError when the class has no name.
    #
    # :nodoc:
    def self.name_for(value) : String
      base = class_name(value).split("::").last.rchop("Sandbox")
      if base.empty?
        raise ArgumentError.new("Name the sandbox #{value.inspect} with a Hash: escalate_to: {name => sandbox}")
      end

      base.gsub(/([A-Z\d])([A-Z][a-z])/, "\\1_\\2").gsub(/([a-z\d])([A-Z])/, "\\1_\\2").downcase
    end

    # Raises ConfigurationError unless *sandbox* can run on this machine.
    #
    # :nodoc:
    def self.verify(sandbox : Runner?) : Nil
      return if sandbox.nil? || sandbox.supported?

      raise ConfigurationError.new(["The configured sandbox cannot run on this machine.", sandbox.reason].compact.join(" "))
    end

    # Returns the class a String names. Raises ConfigurationError when
    # nothing by that name is registered.
    #
    # :nodoc:
    def self.constant(name : String) : Runner.class | CrystalLLM::MXC::Sandbox.class
      @@registry[name.lchop("::")]? || raise ConfigurationError.new("The sandbox #{name} is not defined")
    end

    private def self.backend_name(backend : String | Symbol) : String
      name = backend.to_s
      return name if BACKENDS.includes?(name)

      raise ConfigurationError.new(
        "config.sandbox_backend is #{BACKENDS.map { |known| ":#{known}" }.join(" or ")}, got :#{name}")
    end

    private def self.class_name(value : String) : String
      value
    end

    private def self.class_name(value : Class) : String
      value.name
    end

    private def self.class_name(value) : String
      value.class.name
    end
  end
end

require "./mxc"
require "./sandbox/landlock"
require "./sandbox/mxc"

CrystalLLM::Sandbox.register("CrystalLLM::MXC::Sandbox", CrystalLLM::MXC::Sandbox)
