# ported from lib/ruby_llm/code_execution/packages.rb @ ruby_llm 2.3.0
require "digest/sha256"
require "file_utils"
require "json"

module CrystalLLM
  class CodeExecution < Tool
    # The Ruby and Node.js installations, gems, Python packages, and npm
    # packages code runs with. Declared packages are installed once per
    # set, in the sandbox with only their registries reachable, into a
    # directory under `Configuration#package_cache_dir` that every later run
    # mounts read-only. A prebuilt GEM_HOME, virtualenv, or node_modules is
    # mounted as it is. npm packages install without running their scripts.
    #
    # An install asks its sandbox for a host allow-list. A sandbox that
    # cannot give one refuses the run, as ruby_llm's Landlock backend does,
    # and the error reaches the caller; CrystalLLM's own MXC backends give
    # no network at all, so declared packages cannot be installed on them,
    # and prebuilt ones (`gem_home:`, `virtualenv:`, `node_modules:`) are
    # mounted instead.
    #
    # Divergences from ruby_llm: the Ruby is the one RubyInstallation finds
    # (see there), and the platform in an npm set's cache key is Crystal's
    # target triple (ruby_llm: RUBY_PLATFORM).
    #
    # :nodoc:
    class Packages
      SYSTEM_PATH        = %w[/usr/local/bin /usr/bin /bin]
      RESOLVER_CONFIG    = "/etc/resolv.conf"
      INSTALL_TIMEOUT    =  600
      MAX_FAILURE_OUTPUT = 2000
      REGISTRIES         = {
        "ruby"       => %w[rubygems.org *.rubygems.org],
        "python"     => %w[pypi.org files.pythonhosted.org],
        "javascript" => %w[registry.npmjs.org],
      }

      # Where the resolver configuration is. The specs point it elsewhere.
      #
      # :nodoc:
      class_property resolver_config_path : String = RESOLVER_CONFIG

      alias SandboxSource = Proc(Sandbox::Runner) | Sandbox::Runner

      getter gems : Array(String)
      getter python : Array(String)
      getter npm : Array(String)
      getter installation : RubyInstallation

      # Where installs run.
      setter sandbox : SandboxSource

      @gem_home : String?
      @virtualenv : String?
      @node_modules : String?
      @cache_dir : String?
      @installed_gem_home : String?
      @installed_virtualenv : String?
      @installed_node_modules : String?

      def initialize(*, @sandbox : SandboxSource, cache_dir : String?, gems : Array(String) = [] of String,
                     python : Array(String) = [] of String, npm : Array(String) = [] of String,
                     gem_home : String? = nil, virtualenv : String? = nil, node_modules : String? = nil,
                     @node : NodeInstallation? = nil, @installation : RubyInstallation = RubyInstallation.current)
        @npm = npm.dup
        @node_modules = node_modules.try { |path| File.expand_path(path, home: true) }
        @cache_dir = cache_dir.try { |path| File.expand_path(path, home: true) }
        @gems = gems.dup
        @python = python.dup
        @gem_home = gem_home.try { |path| File.expand_path(path, home: true) }
        @virtualenv = virtualenv.try { |path| File.expand_path(path, home: true) }
        @lock = Mutex.new
      end

      def gem_names : Array(String)
        gem_home = @gem_home
        return gems if gems.any? || gem_home.nil?

        Dir.glob(File.join(gem_home, "specifications", "*.gemspec"))
          .map { |path| File.basename(path, ".gemspec").sub(/-\d[\w.]*(?:-[a-z][^.]*)?\z/, "") }.uniq.sort
      end

      def python_names : Array(String)
        virtualenv = @virtualenv
        return python if python.any? || virtualenv.nil?

        Dir.glob(File.join(virtualenv, "lib", "python*", "site-packages", "*.dist-info"))
          .map { |path| File.basename(path, ".dist-info").sub(/-[^-]+\z/, "") }.uniq.sort
      end

      def npm_names : Array(String)
        node_modules = @node_modules
        return npm if npm.any? || node_modules.nil?

        manifest = File.join(File.dirname(node_modules), "package.json")
        return [] of String unless File.file?(manifest)

        JSON.parse(File.read(manifest))["dependencies"]?.try(&.as_h?).try(&.keys.sort) || [] of String
      rescue JSON::ParseException
        [] of String
      end

      def readable : Array(String)
        home = gem_home
        runtimes + [home, (ruby_gems if home), virtualenv, node_modules].compact
      end

      def runtimes : Array(String)
        @installation.readable + (@node.try(&.readable) || [] of String)
      end

      # Returns *runner* able to load the libraries Ruby links, when it can
      # grant them.
      def with_libraries(runner : Sandbox::Runner) : Sandbox::Runner
        runner.with_libraries_of(@installation.libraries)
      end

      def denied : Array(String)
        @installation.denied - [@gem_home].compact
      end

      def resolver_config(network : Sandbox::Network?) : Array(String)
        config = self.class.resolver_config_path
        return [] of String unless network && File.exists?(config)

        [File.realpath(config)]
      end

      def env(home : String, tmp : String = home) : Hash(String, String)
        gem_home = self.gem_home
        merged = {} of String => String?
        base_env(home, tmp).each { |name, value| merged[name] = value }
        merged["PATH"] = path
        merged["GEM_HOME"] = gem_home
        merged["GEM_PATH"] = gem_home && [gem_home, ruby_gems].join(Process::PATH_DELIMITER)
        merged["VIRTUAL_ENV"] = virtualenv
        merged.compact
      end

      def gem_home : String?
        return @gem_home if gems.empty?

        @lock.synchronize { @installed_gem_home ||= install("ruby", gems) }
      end

      def virtualenv : String?
        return @virtualenv if python.empty?

        @lock.synchronize { @installed_virtualenv ||= install("python", python) }
      end

      def node_modules : String?
        return @node_modules if npm.empty?

        @lock.synchronize { @installed_node_modules ||= File.join(install("javascript", npm), "node_modules") }
      end

      def cache_dir : String
        @cache_dir || raise ConfigurationError.new("Set config.package_cache_dir to install code execution packages")
      end

      def base_env(home : String, tmp : String = home) : Hash(String, String)
        {
          "PATH"           => ([@installation.bindir, @node.try(&.bin_dir)].compact + SYSTEM_PATH).join(Process::PATH_DELIMITER),
          "HOME"           => home,
          "XDG_CACHE_HOME" => File.join(home, ".cache"),
          "TMPDIR"         => tmp,
          "LANG"           => "C.UTF-8",
        }
      end

      def ruby_gems : String
        @installation.ruby_gems(@cache_dir)
      end

      def run(command : Array(String), *, home : String, readable : Array(String) = [] of String,
              writable : Array(String) = [] of String, network : Sandbox::Network? = false,
              env : Hash(String, String) = {} of String => String) : Sandbox::Result
        source = @sandbox
        sandbox = with_libraries(source.is_a?(Proc) ? source.call : source)
        sandbox.run(command, readable: runtimes + resolver_config(network) + readable, denied: denied,
          writable: writable + [home], network: network, env: base_env(home).merge(env),
          timeout: INSTALL_TIMEOUT.to_f64, directory: nil, on_line: nil)
      end

      private def path : String
        parts = [virtualenv.try { |path| File.join(path, "bin") }, gem_home.try { |path| File.join(path, "bin") },
                 @installation.bindir, @node.try(&.bin_dir)].compact
        (parts + SYSTEM_PATH).join(Process::PATH_DELIMITER)
      end

      private def install(kind : String, packages : Array(String)) : String
        directory = File.join(cache_dir, "#{kind}-#{cache_key(kind, packages)}")
        return directory if File.exists?("#{directory}.ready")

        FileUtils.mkdir_p(cache_dir)
        File.open("#{directory}.lock", "a") do |lock|
          lock.flock_exclusive do
            build(kind, directory, packages) unless File.exists?("#{directory}.ready")
          end
        end
        directory
      end

      private def build(kind : String, directory : String, packages : Array(String)) : Nil
        FileUtils.rm_rf(directory)
        FileUtils.mkdir_p(directory)
        with_home do |home|
          case kind
          when "ruby"   then install_gems(directory, packages, home)
          when "python" then install_python(directory, packages, home)
          else               install_npm(directory, packages, home)
          end
        end
        File.write("#{directory}.ready", "#{packages.sort.join("\n")}\n")
      end

      private def install_gems(directory : String, gems : Array(String), home : String) : Nil
        result = run(["ruby", "-S", "gem", "install", "--no-document", "--install-dir", directory,
                      "--bindir", File.join(directory, "bin")] + gems,
          home: home, readable: [ruby_gems], writable: [directory], network: {allow: REGISTRIES["ruby"]},
          env: {"GEM_HOME" => directory, "GEM_PATH" => [directory, ruby_gems].join(Process::PATH_DELIMITER)})
        verify(result, "gems #{gems.join(", ")}")
      end

      private def install_python(directory : String, packages : Array(String), home : String) : Nil
        description = "Python packages #{packages.join(", ")}"
        verify(run(["python3", "-m", "venv", directory], home: home, writable: [directory]), description)
        result = run([File.join(directory, "bin", "python"), "-m", "pip", "install", "--no-input",
                      "--disable-pip-version-check"] + packages,
          home: home, writable: [directory], network: {allow: REGISTRIES["python"]})
        verify(result, description)
      end

      private def install_npm(directory : String, packages : Array(String), home : String) : Nil
        raise Error.new("Could not install npm packages: node is not on the PATH") unless @node.try(&.bin_dir)

        result = run(["npm", "install", "--prefix", directory, "--ignore-scripts", "--no-audit", "--no-fund",
                      "--no-update-notifier"] + packages,
          home: home, writable: [directory], network: {allow: REGISTRIES["javascript"]})
        verify(result, "npm packages #{packages.join(", ")}")
      end

      private def verify(result : Sandbox::Result, description : String) : Nil
        return if result.exit_code.try(&.zero?) && !result.timed_out?

        raise Error.new("Could not install #{description}: #{failure(result)}")
      end

      private def failure(result : Sandbox::Result) : String
        return "timed out after #{INSTALL_TIMEOUT} seconds" if result.timed_out?

        stderr = result.stderr.strip
        blocked = result.blocked
        details = failure_details(stderr)
        blocked.empty? ? details : "#{details} (blocked: #{blocked.join(", ")})"
      end

      private def failure_details(stderr : String) : String
        return stderr if stderr.size <= MAX_FAILURE_OUTPUT

        half = MAX_FAILURE_OUTPUT // 2
        "#{stderr[0, half]}\n[#{stderr.size - MAX_FAILURE_OUTPUT} characters omitted]\n#{stderr[-half..]}"
      end

      private def cache_key(kind : String, packages : Array(String)) : String
        Digest::SHA256.hexdigest([JSON::Any.new(kind), runtime_version(kind), JSON::Any.new(packages.sort.map { |name| JSON::Any.new(name) })].to_json)[0, 24]
      end

      private def runtime_version(kind : String) : JSON::Any
        info = @installation.info
        case kind
        when "ruby"
          Support::JSONValue.any([info.version, info.platform, info.ruby])
        when "javascript"
          Support::JSONValue.any([@node.try(&.version), Crystal::TARGET_TRIPLE])
        else
          JSON::Any.new(with_home { |home| run(["python3", "-c", "import sys; print(sys.version)"], home: home).stdout.strip })
        end
      end

      # Yields a new private temporary directory, removed after the block.
      private def with_home(& : String -> T) : T forall T
        home = File.tempname("crystal_llm-install-")
        Dir.mkdir(home, 0o700)
        begin
          yield home
        ensure
          FileUtils.rm_rf(home)
        end
      end
    end
  end
end
