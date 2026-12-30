# ported from spec/ruby_llm/code_execution/packages_spec.rb @ ruby_llm 2.3.0
# Installs run on FakeSandbox. The Ruby is the `ruby` on the PATH, as
# RubyInstallation finds it, and ruby_llm's `stub_const('RUBY_VERSION')`
# becomes an installation whose Info reports another version. The Node.js
# installations ruby_llm builds with `instance_double` are a NodeInstallation
# subclass with fixed answers, racing threads are fibers, and the resolver
# configuration is the machine's own /etc/resolv.conf where ruby_llm stubs
# `File.exist?` and `File.realpath` (pending on a machine without one).
# Not ported: nothing.

require "../spec_helper"
require "../support/fake_sandbox"
require "file_utils"

module PackagesSpec
  alias Packages = CrystalLLM::CodeExecution::Packages
  alias RubyInstallation = CrystalLLM::CodeExecution::RubyInstallation

  PYTHON_VERSION_CHECK = "import sys; print(sys.version)"

  # A Node.js installation at a fixed place.
  class FakeNode < CrystalLLM::CodeExecution::NodeInstallation
    def initialize(*, @fixed_prefix : String?, @fixed_bin_dir : String?, @fixed_version : String?)
      super()
    end

    def prefix : String?
      @fixed_prefix
    end

    def bin_dir : String?
      @fixed_bin_dir
    end

    def version : String?
      @fixed_version
    end

    def readable : Array(String)
      [@fixed_prefix].compact
    end
  end

  def self.node(version : String = "v26.0.0") : FakeNode
    FakeNode.new(fixed_prefix: "/opt/node", fixed_bin_dir: "/opt/node/bin", fixed_version: version)
  end

  # A sandbox whose installs succeed, in which Python reports *python*.
  def self.sandbox(python : String = "3.14.0") : FakeSandbox
    FakeSandbox.new(handler: ->(run : FakeSandbox::Run) {
      if run.command.includes?(PYTHON_VERSION_CHECK)
        FakeSandbox.result(stdout: "#{python}\n").as(CrystalLLM::Sandbox::Result)
      else
        FakeSandbox.result.as(CrystalLLM::Sandbox::Result)
      end
    })
  end

  def self.failing(result : FakeSandbox::Result) : FakeSandbox
    FakeSandbox.new(handler: ->(_run : FakeSandbox::Run) { result.as(CrystalLLM::Sandbox::Result) })
  end

  def self.ruby_gems(directory : String?) : String
    RubyInstallation.current.ruby_gems(directory)
  end

  def self.gem_path(*directories : String) : String
    directories.join(Process::PATH_DELIMITER)
  end

  # The current Ruby, reporting *version*.
  def self.ruby(version : String) : RubyInstallation
    settings = JSON.parse(RubyInstallation::Info.current.to_json).as_h
    settings["version"] = JSON::Any.new(version)
    RubyInstallation.new(info: RubyInstallation::Info.from_json(settings.to_json))
  end

  def self.with_cache_dir(&)
    directory = File.tempname("crystal_llm-packages-spec")
    Dir.mkdir(directory)
    directory = File.realpath(directory)
    begin
      yield directory
    ensure
      FileUtils.rm_rf(directory)
    end
  end

  def self.with_directory(&)
    with_cache_dir { |directory| yield directory }
  end

  def self.install_error(& : ->) : CrystalLLM::Error
    yield
    raise "expected the install to raise"
  rescue error : CrystalLLM::Error
    error
  end
end

describe CrystalLLM::CodeExecution::Packages do
  it "installs into an absolute directory when the cache directory is relative" do
    PackagesSpec.with_cache_dir do |cache_dir|
      sandbox = PackagesSpec.sandbox
      Dir.cd(cache_dir) do
        home = PackagesSpec::Packages.new(sandbox: sandbox, cache_dir: "relative", gems: %w[prawn]).gem_home.not_nil!

        home.should start_with(File.join(Dir.current, "relative", ""))
        sandbox.runs.last.writable.should contain(home)
      end
    end
  end

  describe "declared gems" do
    it "installs them in the sandbox with only RubyGems reachable" do
      PackagesSpec.with_cache_dir do |cache_dir|
        sandbox = PackagesSpec.sandbox
        directory = PackagesSpec::Packages.new(sandbox: sandbox, cache_dir: cache_dir, gems: %w[rubyzip prawn]).gem_home.not_nil!
        run = sandbox.runs.last
        ruby_gems = PackagesSpec.ruby_gems(cache_dir)

        File.dirname(directory).should eq(cache_dir)
        run.command.should eq(["ruby", "-S", "gem", "install", "--no-document", "--install-dir", directory,
                               "--bindir", File.join(directory, "bin"), "rubyzip", "prawn"])
        run.network.should eq({allow: %w[rubygems.org *.rubygems.org]})
        run.writable.should contain(directory)
        run.env["GEM_HOME"]?.should eq(directory)
        run.env["GEM_PATH"]?.should eq(PackagesSpec.gem_path(directory, ruby_gems))
        if prefix = PackagesSpec::RubyInstallation.current.info.prefix
          run.readable.should contain(prefix)
        end
        run.readable.should contain(ruby_gems)
        File.exists?("#{directory}.ready").should be_true
      end
    end

    it "lets the installer load the libraries Ruby's extensions link" do
      PackagesSpec.with_cache_dir do |cache_dir|
        sandbox = PackagesSpec.sandbox
        PackagesSpec::Packages.new(sandbox: sandbox, cache_dir: cache_dir, gems: %w[prawn]).gem_home

        sandbox.runs.last.libraries.should eq(PackagesSpec::RubyInstallation.current.libraries)
      end
    end

    it "lets the installer read the resolver configuration a symlink leads to, not the link" do
      PackagesSpec.with_cache_dir do |cache_dir|
        etc = File.join(File.realpath(cache_dir), "etc")
        Dir.mkdir(etc)
        target = File.join(etc, "stub-resolv.conf")
        link = File.join(etc, "resolv.conf")
        File.write(target, "nameserver 127.0.0.53\n")
        File.symlink(target, link)
        PackagesSpec::Packages.resolver_config_path = link
        sandbox = PackagesSpec.sandbox
        PackagesSpec::Packages.new(sandbox: sandbox, cache_dir: cache_dir, gems: %w[prawn]).gem_home

        sandbox.runs.last.readable.should contain(target)
        sandbox.runs.last.readable.should_not contain(link)
      ensure
        PackagesSpec::Packages.resolver_config_path = PackagesSpec::Packages::RESOLVER_CONFIG
      end
    end

    it "hides the application's gems from the installer" do
      PackagesSpec.with_cache_dir do |cache_dir|
        sandbox = PackagesSpec.sandbox
        PackagesSpec::Packages.new(sandbox: sandbox, cache_dir: cache_dir, gems: %w[prawn]).gem_home

        sandbox.runs.last.denied.should eq(PackagesSpec::RubyInstallation.current.denied)
      end
    end

    it "mounts the gems read-only and puts them on the gem path" do
      PackagesSpec.with_cache_dir do |cache_dir|
        gems = PackagesSpec::Packages.new(sandbox: PackagesSpec.sandbox, cache_dir: cache_dir, gems: %w[prawn])
        directory = gems.gem_home.not_nil!
        env = gems.env("/home")
        ruby_gems = PackagesSpec.ruby_gems(cache_dir)

        gems.readable.should contain(directory)
        gems.readable.should contain(ruby_gems)
        env["GEM_PATH"].should eq(PackagesSpec.gem_path(directory, ruby_gems))
        env["GEM_HOME"].should eq(directory)
        if default_dir = PackagesSpec::RubyInstallation.current.info.gem_dir
          env["GEM_PATH"].split(Process::PATH_DELIMITER).should_not contain(default_dir)
        end
        env["PATH"].should start_with(File.join(directory, "bin"))
        env.has_key?("VIRTUAL_ENV").should be_false
      end
    end

    it "installs each set once, whatever the order" do
      PackagesSpec.with_cache_dir do |cache_dir|
        sandbox = PackagesSpec.sandbox
        first = PackagesSpec::Packages.new(sandbox: sandbox, cache_dir: cache_dir, gems: %w[prawn rubyzip]).gem_home
        second = PackagesSpec::Packages.new(sandbox: sandbox, cache_dir: cache_dir, gems: %w[rubyzip prawn]).gem_home

        second.should eq(first)
        sandbox.runs.count(&.command.includes?("install")).should eq(1)
      end
    end

    it "keys the set by the Ruby that runs it" do
      PackagesSpec.with_cache_dir do |cache_dir|
        sandbox = PackagesSpec.sandbox
        first = PackagesSpec::Packages.new(sandbox: sandbox, cache_dir: cache_dir, gems: %w[prawn]).gem_home
        other = PackagesSpec::Packages.new(sandbox: sandbox, cache_dir: cache_dir, gems: %w[prawn],
          installation: PackagesSpec.ruby("9.9.9"))

        other.gem_home.should_not eq(first)
      end
    end

    it "installs once when processes race for the same set" do
      PackagesSpec.with_cache_dir do |cache_dir|
        sandbox = FakeSandbox.new(handler: ->(_run : FakeSandbox::Run) {
          sleep 50.milliseconds
          FakeSandbox.result.as(CrystalLLM::Sandbox::Result)
        })
        done = Channel(String?).new
        4.times do
          spawn do
            done.send(PackagesSpec::Packages.new(sandbox: sandbox, cache_dir: cache_dir, gems: %w[prawn]).gem_home)
          end
        end
        directories = Array.new(4) { done.receive }

        directories.uniq.size.should eq(1)
        sandbox.runs.size.should eq(1)
      end
    end

    it "raises with the installer output and leaves nothing to reuse" do
      PackagesSpec.with_cache_dir do |cache_dir|
        sandbox = PackagesSpec.failing(FakeSandbox.result(exit_code: 1, stderr: "ERROR: could not find gem nope",
          blocked: ["evil.example:443"]))

        expect_raises(CrystalLLM::Error, /Could not install gems nope: ERROR: could not find gem nope \(blocked: evil/) do
          PackagesSpec::Packages.new(sandbox: sandbox, cache_dir: cache_dir, gems: %w[nope]).gem_home
        end
        Dir.glob(File.join(cache_dir, "ruby-*.ready")).should be_empty
      end
    end

    it "keeps the start and the end of a long installer output" do
      PackagesSpec.with_cache_dir do |cache_dir|
        stderr = "ERROR:  While executing gem ... (Gem::Exception)\n    OpenSSL is not available\n" \
                 "#{"\t/ruby/lib/rubygems/request.rb:53:in `configure_connection_for_https'\n" * 40}" \
                 "\t/ruby/bin/gem:12:in `<main>'"
        sandbox = PackagesSpec.failing(FakeSandbox.result(exit_code: 1, stderr: stderr))

        error = PackagesSpec.install_error do
          PackagesSpec::Packages.new(sandbox: sandbox, cache_dir: cache_dir, gems: %w[prawn]).gem_home
        end
        message = error.message.to_s

        message.should start_with("Could not install gems prawn: ERROR:  While executing gem ... " \
                                  "(Gem::Exception)\n    OpenSSL is not available\n")
        message.should contain("[#{stderr.size - 2000} characters omitted]")
        message.should end_with("\t/ruby/bin/gem:12:in `<main>'")
      end
    end

    it "keeps an installer output of exactly the limit whole" do
      PackagesSpec.with_cache_dir do |cache_dir|
        stderr = "ERROR: #{"x" * 1993}"
        sandbox = PackagesSpec.failing(FakeSandbox.result(exit_code: 1, stderr: stderr))

        error = PackagesSpec.install_error do
          PackagesSpec::Packages.new(sandbox: sandbox, cache_dir: cache_dir, gems: %w[prawn]).gem_home
        end

        error.message.should eq("Could not install gems prawn: #{stderr}")
      end
    end

    it "reports an install that ran out of time" do
      PackagesSpec.with_cache_dir do |cache_dir|
        sandbox = PackagesSpec.failing(FakeSandbox.result(exit_code: nil, timed_out: true))

        expect_raises(CrystalLLM::Error, /timed out after 600 seconds/) do
          PackagesSpec::Packages.new(sandbox: sandbox, cache_dir: cache_dir, gems: %w[prawn]).gem_home
        end
      end
    end

    it "raises ConfigurationError without a cache directory" do
      expect_raises(CrystalLLM::ConfigurationError, /package_cache_dir/) do
        PackagesSpec::Packages.new(sandbox: PackagesSpec.sandbox, cache_dir: nil, gems: %w[prawn]).gem_home
      end
    end
  end

  describe "prebuilt environments" do
    it "mounts a prebuilt GEM_HOME without installing" do
      PackagesSpec.with_cache_dir do |cache_dir|
        PackagesSpec.with_directory do |home|
          FileUtils.mkdir_p(File.join(home, "specifications"))
          File.write(File.join(home, "specifications", "prawn-2.5.0.gemspec"), "")
          File.write(File.join(home, "specifications", "pdf-core-0.10.0.gemspec"), "")
          sandbox = PackagesSpec.sandbox
          gems = PackagesSpec::Packages.new(sandbox: sandbox, cache_dir: cache_dir, gem_home: home)
          ruby_gems = PackagesSpec.ruby_gems(cache_dir)

          gems.gem_home.should eq(home)
          gems.readable.should contain(home)
          gems.readable.should contain(ruby_gems)
          gems.env("/home")["GEM_HOME"]?.should eq(home)
          gems.env("/home")["GEM_PATH"]?.should eq(PackagesSpec.gem_path(home, ruby_gems))
          gems.gem_names.should eq(%w[pdf-core prawn])
          sandbox.runs.should be_empty
        end
      end
    end

    it "names platform gems without their version and platform" do
      PackagesSpec.with_cache_dir do |cache_dir|
        PackagesSpec.with_directory do |home|
          FileUtils.mkdir_p(File.join(home, "specifications"))
          %w[
            rack-3.1.8 net-http2-0.18.5 ffi-1.17.0-x86_64-linux-gnu google-protobuf-4.29.3-x86_64-linux
            nokogiri-1.18.10-x86_64-linux-gnu nokogiri-1.18.10-java
          ].each { |name| File.write(File.join(home, "specifications", "#{name}.gemspec"), "") }

          PackagesSpec::Packages.new(sandbox: PackagesSpec.sandbox, cache_dir: cache_dir, gem_home: home).gem_names
            .should eq(%w[ffi google-protobuf net-http2 nokogiri rack])
        end
      end
    end

    it "leaves the application gems off the gem path without a cache directory" do
      PackagesSpec.with_directory do |home|
        gems = PackagesSpec::Packages.new(sandbox: PackagesSpec.sandbox, cache_dir: nil, gem_home: home)
        path = gems.env("/home")["GEM_PATH"].split(Process::PATH_DELIMITER)

        path.first.should eq(home)
        if default_dir = PackagesSpec::RubyInstallation.current.info.gem_dir
          path.should_not contain(default_dir)
        end
        gems.readable.should contain(path.last)
        File.directory?(File.join(path.last, "specifications")).should be_true
      end
    end

    it "mounts a prebuilt virtualenv without installing" do
      PackagesSpec.with_cache_dir do |cache_dir|
        PackagesSpec.with_directory do |venv|
          FileUtils.mkdir_p(File.join(venv, "lib", "python3.12", "site-packages", "pandas-2.2.3.dist-info"))
          sandbox = PackagesSpec.sandbox
          python = PackagesSpec::Packages.new(sandbox: sandbox, cache_dir: cache_dir, virtualenv: venv)

          python.virtualenv.should eq(venv)
          python.env("/home")["VIRTUAL_ENV"]?.should eq(venv)
          python.python_names.should eq(%w[pandas])
          sandbox.runs.should be_empty
        end
      end
    end

    it "lists the declared packages without installing them" do
      PackagesSpec.with_cache_dir do |cache_dir|
        sandbox = PackagesSpec.sandbox
        set = PackagesSpec::Packages.new(sandbox: sandbox, cache_dir: cache_dir, gems: %w[prawn], python: %w[pandas])

        [set.gem_names, set.python_names].should eq([%w[prawn], %w[pandas]])
        sandbox.runs.should be_empty
      end
    end
  end

  describe "declared Python packages" do
    it "creates a virtualenv and installs into it with only PyPI reachable" do
      PackagesSpec.with_cache_dir do |cache_dir|
        sandbox = PackagesSpec.sandbox
        directory = PackagesSpec::Packages.new(sandbox: sandbox, cache_dir: cache_dir, python: %w[pandas]).virtualenv.not_nil!
        venv, pip = sandbox.runs.last(2)

        venv.command.should eq(["python3", "-m", "venv", directory])
        venv.network.should eq(false)
        pip.command.should eq([File.join(directory, "bin", "python"), "-m", "pip", "install", "--no-input",
                               "--disable-pip-version-check", "pandas"])
        pip.network.should eq({allow: %w[pypi.org files.pythonhosted.org]})
        pip.writable.should contain(directory)
      end
    end

    it "activates the virtualenv for runs" do
      PackagesSpec.with_cache_dir do |cache_dir|
        python = PackagesSpec::Packages.new(sandbox: PackagesSpec.sandbox, cache_dir: cache_dir, python: %w[pandas])
        directory = python.virtualenv.not_nil!
        env = python.env("/home")

        env["VIRTUAL_ENV"].should eq(directory)
        env["PATH"].should start_with(File.join(directory, "bin"))
        python.readable.should contain(directory)
      end
    end

    it "keys the set by the Python in the sandbox" do
      PackagesSpec.with_cache_dir do |cache_dir|
        first = PackagesSpec::Packages.new(sandbox: PackagesSpec.sandbox, cache_dir: cache_dir, python: %w[pandas]).virtualenv
        other = PackagesSpec.sandbox("3.15.0")

        PackagesSpec::Packages.new(sandbox: other, cache_dir: cache_dir, python: %w[pandas]).virtualenv.should_not eq(first)
      end
    end
  end

  it "gives runs without packages only the Ruby installation" do
    PackagesSpec.with_cache_dir do |cache_dir|
      sandbox = PackagesSpec.sandbox
      none = PackagesSpec::Packages.new(sandbox: sandbox, cache_dir: cache_dir)
      info = PackagesSpec::RubyInstallation.current.info

      none.readable.each do |path|
        (path.starts_with?(info.prefix.to_s) || path == info.gem_dir).should be_true
      end
      env = none.env("/home", "/tmp/run")
      env["HOME"]?.should eq("/home")
      env["XDG_CACHE_HOME"]?.should eq("/home/.cache")
      env["TMPDIR"]?.should eq("/tmp/run")
      none.env("/home").keys.sort.should eq(%w[PATH HOME XDG_CACHE_HOME TMPDIR LANG].sort)
      sandbox.runs.should be_empty
    end
  end

  describe "npm packages" do
    it "installs them in the sandbox with only the npm registry reachable and no install scripts" do
      PackagesSpec.with_cache_dir do |cache_dir|
        sandbox = PackagesSpec.sandbox
        node_modules = PackagesSpec::Packages.new(sandbox: sandbox, cache_dir: cache_dir, npm: %w[pptxgenjs docx],
          node: PackagesSpec.node).node_modules.not_nil!
        directory = File.dirname(node_modules)
        run = sandbox.runs.last

        File.basename(node_modules).should eq("node_modules")
        File.dirname(directory).should eq(cache_dir)
        run.command.should eq(["npm", "install", "--prefix", directory, "--ignore-scripts", "--no-audit",
                               "--no-fund", "--no-update-notifier", "pptxgenjs", "docx"])
        run.network.should eq({allow: %w[registry.npmjs.org]})
        run.writable.should contain(directory)
        run.readable.should contain("/opt/node")
        run.env["PATH"].split(Process::PATH_DELIMITER).should contain("/opt/node/bin")
      end
    end

    it "mounts Node and the packages read-only, with node on the PATH" do
      PackagesSpec.with_cache_dir do |cache_dir|
        npm = PackagesSpec::Packages.new(sandbox: PackagesSpec.sandbox, cache_dir: cache_dir, npm: %w[docx],
          node: PackagesSpec.node)

        npm.readable.should contain("/opt/node")
        npm.readable.should contain(npm.node_modules.not_nil!)
        npm.env("/home")["PATH"].split(Process::PATH_DELIMITER).should contain("/opt/node/bin")
        npm.npm_names.should eq(%w[docx])
      end
    end

    it "installs again for another Node version" do
      PackagesSpec.with_cache_dir do |cache_dir|
        sandbox = PackagesSpec.sandbox
        first = PackagesSpec::Packages.new(sandbox: sandbox, cache_dir: cache_dir, npm: %w[docx],
          node: PackagesSpec.node).node_modules
        newer = PackagesSpec.node("v27.0.0")

        PackagesSpec::Packages.new(sandbox: sandbox, cache_dir: cache_dir, npm: %w[docx], node: newer)
          .node_modules.should_not eq(first)
      end
    end

    it "mounts a prebuilt node_modules and lists what its package.json declares" do
      PackagesSpec.with_cache_dir do |cache_dir|
        PackagesSpec.with_directory do |project|
          File.write(File.join(project, "package.json"), ({"dependencies" => {"pptxgenjs" => "^4", "docx" => "^9"}}).to_json)
          FileUtils.mkdir_p(File.join(project, "node_modules", "jszip"))
          sandbox = PackagesSpec.sandbox
          npm = PackagesSpec::Packages.new(sandbox: sandbox, cache_dir: cache_dir,
            node_modules: File.join(project, "node_modules"), node: PackagesSpec.node)

          npm.node_modules.should eq(File.join(project, "node_modules"))
          npm.npm_names.should eq(%w[docx pptxgenjs])
          sandbox.runs.should be_empty
        end
      end
    end

    it "raises without node on the PATH" do
      PackagesSpec.with_cache_dir do |cache_dir|
        missing = PackagesSpec::FakeNode.new(fixed_prefix: nil, fixed_bin_dir: nil, fixed_version: nil)

        expect_raises(CrystalLLM::Error, /node is not/) do
          PackagesSpec::Packages.new(sandbox: PackagesSpec.sandbox, cache_dir: cache_dir, npm: %w[docx],
            node: missing).node_modules
        end
      end
    end
  end
end
