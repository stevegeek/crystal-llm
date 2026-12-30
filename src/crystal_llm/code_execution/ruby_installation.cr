# ported from lib/ruby_llm/code_execution/ruby_installation.rb @ ruby_llm 2.3.0
require "digest/sha256"
require "file_utils"
require "json"

module CrystalLLM
  class CodeExecution < Tool
    # The Ruby code execution runs, as it mounts it: the installation
    # read-only, with every gem in its gem directory hidden except Ruby's
    # default and bundled gems, and every other gem directory hidden
    # entirely, as are Bundler's git checkouts and RubyGems' cache and
    # documents. RubyGems lists the plugins directory on every `gem`
    # command, so only the plugins of other gems are hidden, not the
    # directory.
    #
    # Divergences from ruby_llm:
    # - ruby_llm mounts the Ruby the application runs on. A Crystal
    #   application runs on none, so this is the Ruby the application's PATH
    #   finds, as NodeInstallation is for Node.js: `Info.query` asks it for
    #   what ruby_llm reads from RbConfig and Gem in its own process. Without
    #   a Ruby on the PATH there is nothing to mount, and the Ruby language
    #   check fails in the sandbox.
    # - A gemspec's name and full name are read from its `# stub:` line,
    #   which RubyGems writes into every installed gemspec, and otherwise
    #   from its file name, which RubyGems makes the full name; ruby_llm
    #   loads the gemspec through Gem::StubSpecification.
    #
    # :nodoc:
    class RubyInstallation
      HIDDEN_DIRECTORIES = %w[bundler cache doc]
      BUILD_MARKER       = "gem.build_complete"

      # Ruby's bundled gems that Gem::BUNDLED_GEMS::SINCE may leave out, by
      # the Ruby version that first bundled them. SINCE lists only the gems
      # that recently stopped being default gems, and an installed Ruby
      # keeps no other list of them.
      BUNDLED_GEMS = {
        "3.2" => %w[minitest power_assert rake test-unit rexml rss net-ftp net-imap net-pop net-smtp matrix prime
          rbs typeprof debug],
        "3.4" => %w[repl_type_completor],
        "4.0" => %w[readline],
      }

      # What ruby_llm reads from RbConfig and Gem: the settings of a Ruby
      # installation.
      #
      # Crystal-only.
      class Info
        include JSON::Serializable

        getter prefix : String?
        getter gem_dir : String?
        getter gem_path : Array(String) = [] of String
        getter ruby : String?
        getter bindir : String?
        getter archdir : String?
        getter dlext : String?
        getter libdir : String?
        getter libruby_so : String?
        getter enable_shared : String?
        getter version : String?
        getter platform : String?
        getter srcdir : String?
        getter local_platform : String?
        getter extension_api_version : String?
        getter bundled_gems_since : Array(String) = [] of String

        # The Ruby script that prints a Ruby's Info as JSON.
        SCRIPT = <<-'RUBY'
          require "json"
          require "rbconfig"
          config = RbConfig::CONFIG
          since = begin
            require "bundled_gems" unless defined?(Gem::BUNDLED_GEMS)
            Gem::BUNDLED_GEMS::SINCE.keys
          rescue LoadError, NameError
            []
          end
          puts JSON.generate(
            prefix: config["prefix"], gem_dir: Gem.default_dir, gem_path: Gem.path, ruby: RbConfig.ruby,
            bindir: config["bindir"], archdir: config["archdir"], dlext: config["DLEXT"], libdir: config["libdir"],
            libruby_so: config["LIBRUBY_SO"], enable_shared: config["ENABLE_SHARED"], version: RUBY_VERSION,
            platform: RUBY_PLATFORM, srcdir: config["srcdir"], local_platform: Gem::Platform.local.to_s,
            extension_api_version: Gem.extension_api_version, bundled_gems_since: since
          )
        RUBY

        @@current : Info?

        # The Info of the Ruby the PATH finds, asked once.
        def self.current : Info
          @@current ||= query
        end

        # Asks *ruby* for its Info. Returns an empty one when it cannot run.
        def self.query(ruby : String = "ruby") : Info
          output = IO::Memory.new
          status = Process.run(ruby, ["-e", SCRIPT], output: output, error: IO::Memory.new)
          status.success? ? from_json(output.to_s) : new
        rescue IO::Error | JSON::ParseException
          new
        end

        def initialize(*, @prefix : String? = nil, @gem_dir : String? = nil, @gem_path : Array(String) = [] of String,
                       @ruby : String? = nil, @bindir : String? = nil, @archdir : String? = nil,
                       @dlext : String? = nil, @libdir : String? = nil, @libruby_so : String? = nil,
                       @enable_shared : String? = nil, @version : String? = nil, @platform : String? = nil,
                       @srcdir : String? = nil, @local_platform : String? = nil,
                       @extension_api_version : String? = nil, @bundled_gems_since : Array(String) = [] of String)
        end
      end

      # A gemspec in a gem directory: the gem's name, its full name, and the
      # file it was read from.
      #
      # :nodoc:
      record Stub, name : String, full_name : String, loaded_from : String do
        STUB_LINE = "# stub: "

        def self.read(path : String) : Stub
          full_name = File.basename(path, ".gemspec")
          name = full_name.sub(/-\d[\w.]*(?:-[a-z][^.]*)?\z/, "")
          File.each_line(path) do |line|
            next unless line.starts_with?(STUB_LINE)

            name, version, platform = line.lchop(STUB_LINE).split(' ', 4) + ["", "", ""]
            full_name = platform.empty? || platform == "ruby" ? "#{name}-#{version}" : "#{name}-#{version}-#{platform}"
            break
          end
          new(name, full_name, path)
        end
      end

      @@current : RubyInstallation?
      @libraries : Array(String)?
      @denied : Array(String)?
      @default_gems : Array(String)?
      @bundled_gems : Array(String)?
      @private_dir : String?

      getter info : Info

      def self.current : RubyInstallation
        @@current ||= new
      end

      def initialize(*, prefix : String? = nil, gem_dir : String? = nil, gem_path : Array(String)? = nil,
                     @info : Info = Info.current)
        @prefix = prefix || @info.prefix
        @gem_dir = gem_dir || @info.gem_dir
        @gem_path = gem_path || @info.gem_path
      end

      # Returns the bin directory of this Ruby, or nil without one.
      def bindir : String?
        @info.bindir
      end

      def version : String?
        @info.version
      end

      def readable : Array(String)
        prefix = @prefix
        return [] of String unless prefix

        gem_dir = @gem_dir
        gem_dir.nil? || gem_dir.starts_with?(File.join(prefix, "")) ? [prefix] : [prefix, gem_dir]
      end

      # Returns Ruby, its shared library, and its extensions: the files
      # whose own libraries a sandbox lets Ruby load.
      def libraries : Array(String)
        @libraries ||= begin
          extensions = @info.archdir.try { |archdir| Dir.glob(File.join(archdir, "**", "*.#{@info.dlext}")) }
          ([@info.ruby, shared_library].compact + (extensions || [] of String)).select { |path| File.file?(path) }
        end
      end

      def denied : Array(String)
        @denied ||= begin
          gem_dir = @gem_dir
          paths = application_gems.flat_map { |stub| gem_paths(stub) }
          paths.concat(HIDDEN_DIRECTORIES.map { |name| File.join(gem_dir, name) }) if gem_dir
          paths.concat(@gem_path - [gem_dir].compact)
          paths.select { |path| File.exists?(path) }.uniq
        end
      end

      # Returns a directory, built once under *cache_dir*, or under a
      # private temporary directory without one, that holds only Ruby's
      # bundled gems: their gemspecs, and links to their files. A GEM_PATH
      # with it instead of the gem directory finds no hidden gem, so `gem
      # install` installs every dependency and RubyGems never activates a
      # gem whose files the sandbox hides. Default gems load from any
      # GEM_PATH.
      def ruby_gems(cache_dir : String?) : String
        cache_dir ||= (@private_dir ||= make_private_dir)
        directory = File.join(cache_dir, "bundled-gems-#{ruby_gems_key}")
        return directory if File.exists?("#{directory}.ready")

        FileUtils.mkdir_p(cache_dir)
        File.open("#{directory}.lock", "a") do |lock|
          lock.flock_exclusive do
            link_ruby_gems(directory) unless File.exists?("#{directory}.ready")
          end
        end
        directory
      end

      def ruby_gem?(name : String) : Bool
        default_gems.includes?(name) || bundled_gems.includes?(name)
      end

      # Returns the gems Ruby bundles: those its source lists, or else those
      # its version bundles and Gem::BUNDLED_GEMS names.
      def bundled_gems : Array(String)
        @bundled_gems ||= bundled_gems_file || (bundled_gems_table | @info.bundled_gems_since)
      end

      private def make_private_dir : String
        path = File.tempname("crystal_llm-ruby-gems-")
        Dir.mkdir(path, 0o700)
        path
      end

      private def shared_library : String?
        return unless @info.enable_shared == "yes"

        libdir = @info.libdir
        library = @info.libruby_so
        File.join(libdir, library) if libdir && library
      end

      private def application_gems : Array(Stub)
        installed_stubs.reject { |stub| ruby_gem?(stub.name) }
      end

      private def installed_stubs : Array(Stub)
        gem_dir = @gem_dir
        return [] of Stub unless gem_dir

        Dir.glob(File.join(gem_dir, "specifications", "*.gemspec")).sort.map { |path| Stub.read(path) }
      end

      private def bundled_gem_stubs : Array(Stub)
        installed_stubs.select { |stub| bundled_gems.includes?(stub.name) && !default_gems.includes?(stub.name) }
      end

      private def ruby_gems_key : String
        parts = [@info.ruby.to_s, @info.version.to_s] + bundled_gem_stubs.map(&.full_name)
        Digest::SHA256.hexdigest(parts.join("\n"))[0, 24]
      end

      private def link_ruby_gems(directory : String) : Nil
        gem_dir = @gem_dir.to_s
        FileUtils.rm_rf(directory)
        FileUtils.mkdir_p(File.join(directory, "specifications"))
        bundled_gem_stubs.each do |stub|
          [File.join(gem_dir, "gems", stub.full_name), extensions_dir(stub)].each do |path|
            next unless File.exists?(path)

            link = File.join(directory, path.lchop(File.join(gem_dir, "")))
            FileUtils.mkdir_p(File.dirname(link))
            File.symlink(path, link)
          end
          FileUtils.cp(stub.loaded_from, File.join(directory, "specifications"))
        end
        File.write("#{directory}.ready", "")
      end

      private def extensions_dir(stub : Stub) : String
        File.join(@gem_dir.to_s, "extensions", @info.local_platform.to_s, @info.extension_api_version.to_s,
          stub.full_name)
      end

      private def gem_paths(stub : Stub) : Array(String)
        gem_dir = @gem_dir.to_s
        extensions = extensions_dir(stub)
        built = Dir.exists?(extensions) ? Dir.children(extensions) - [BUILD_MARKER] : [] of String
        [File.join(gem_dir, "gems", stub.full_name)] + built.map { |name| File.join(extensions, name) } +
          [File.join(gem_dir, "plugins", "#{stub.name}_plugin.rb")]
      end

      private def default_gems : Array(String)
        @default_gems ||= begin
          gem_dir = @gem_dir
          paths = gem_dir ? Dir.glob(File.join(gem_dir, "specifications", "default", "*.gemspec")) : [] of String
          paths.map { |path| Stub.read(path).name }
        end
      end

      private def bundled_gems_table : Array(String)
        ruby = version_segments(@info.version.to_s)
        BUNDLED_GEMS.select { |version, _| (ruby <=> version_segments(version)) >= 0 }.values.flatten
      end

      private def bundled_gems_file : Array(String)?
        path = "#{@info.srcdir}/gems/bundled_gems"
        return unless File.file?(path)

        File.read_lines(path).compact_map do |line|
          line.split.first? unless line.starts_with?('#') || line.strip.empty?
        end
      end

      # The leading numeric segments of a version, as Gem::Version compares
      # released versions, padded to three.
      private def version_segments(version : String) : Array(Int32)
        segments = version.split('.').map(&.to_i?).take_while { |segment| !segment.nil? }.map(&.not_nil!)
        segments + [0] * {3 - segments.size, 0}.max
      end
    end
  end
end
