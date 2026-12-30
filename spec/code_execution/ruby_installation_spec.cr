# ported from spec/ruby_llm/code_execution/ruby_installation_spec.rb @ ruby_llm 2.3.0
# ruby_llm stubs RbConfig::CONFIG, RUBY_VERSION, and the installation's
# `bundled_gems` and `bundled_gems_constant`. Here the settings come from a
# RubyInstallation::Info: the one the `ruby` on the PATH reports, or a copy
# of it with other values (`srcdir`, `version`, `libdir`, `bundled_gems_since`,
# which is what `bundled_gems_constant` returns upstream). The stubbed
# `bundled_gems` is a subclass that returns `csv`. The examples that read the
# real Ruby's settings are pending without a `ruby` on the PATH.
# Not ported: nothing.

require "../spec_helper"
require "file_utils"

module RubyInstallationSpec
  alias RubyInstallation = CrystalLLM::CodeExecution::RubyInstallation
  alias Info = RubyInstallation::Info

  # An installation whose only bundled gem is csv.
  class CsvBundled < RubyInstallation
    def bundled_gems : Array(String)
      %w[csv]
    end
  end

  # The current Ruby's Info, with *changes* to its settings.
  def self.info(changes = {} of String => JSON::Any) : Info
    settings = JSON.parse(Info.current.to_json).as_h
    changes.each { |name, value| settings[name] = value }
    Info.from_json(settings.to_json)
  end

  def self.require_ruby! : Nil
    pending!("ruby is not on the PATH") unless Info.current.ruby
  end

  # A Ruby installation laid out in a temporary directory: a gem directory
  # holding json as a default gem and again as an installed one, csv, and
  # rspec-core with a built extension and a plugin.
  class Fixture
    getter root : String
    getter prefix : String
    getter gem_dir : String
    getter bundle : String

    def initialize(@root : String)
      @prefix = File.join(root, "ruby")
      @gem_dir = File.join(prefix, "lib", "ruby", "gems", "4.0.0")
      @bundle = File.join(root, "bundle")
      [bundle, File.join(gem_dir, "cache"), File.join(gem_dir, "plugins")].each { |path| FileUtils.mkdir_p(path) }
      install("json", "2.10.0", default: true)
      install("json", "2.15.0")
      install("csv", "3.3.5")
      install("rspec-core", "3.13.0")
      FileUtils.mkdir_p(File.join(extensions, "rspec-core-3.13.0"))
      File.write(File.join(extensions, "rspec-core-3.13.0", "gem.build_complete"), "")
      File.write(File.join(extensions, "rspec-core-3.13.0", "native.so"), "")
      File.write(File.join(gem_dir, "plugins", "rspec-core_plugin.rb"), "")
      File.write(File.join(gem_dir, "plugins", "csv_plugin.rb"), "")
    end

    def extensions : String
      info = Info.current
      File.join(gem_dir, "extensions", info.local_platform.to_s, info.extension_api_version.to_s)
    end

    # The installation, with csv as its only bundled gem.
    def installation : RubyInstallation
      CsvBundled.new(prefix: prefix, gem_dir: gem_dir, gem_path: [bundle, gem_dir])
    end

    # The installation, its bundled gems read from *info*.
    def installation(info : Info) : RubyInstallation
      RubyInstallation.new(prefix: prefix, gem_dir: gem_dir, gem_path: [bundle, gem_dir], info: info)
    end

    def install(name : String, version : String, *, default : Bool = false) : Nil
      specifications = File.join([gem_dir, "specifications"] + (default ? ["default"] : [] of String))
      FileUtils.mkdir_p(specifications)
      File.write(File.join(specifications, "#{name}-#{version}.gemspec"), <<-RUBY)
        # stub: #{name} #{version} ruby lib
        Gem::Specification.new do |s|
          s.name = "#{name}"
          s.version = "#{version}"
        end
        RUBY
      FileUtils.mkdir_p(File.join(gem_dir, "gems", "#{name}-#{version}"))
    end
  end

  def self.with_fixture(&)
    root = File.tempname("crystal_llm-ruby-spec")
    Dir.mkdir(root)
    begin
      yield Fixture.new(root)
    ensure
      FileUtils.rm_rf(root)
    end
  end
end

describe CrystalLLM::CodeExecution::RubyInstallation do
  it "mounts the Ruby installation" do
    RubyInstallationSpec.with_fixture do |ruby|
      ruby.installation.readable.should eq([ruby.prefix])
    end
  end

  it "names Ruby, its shared library, and its extensions for their libraries" do
    RubyInstallationSpec.require_ruby!
    RubyInstallationSpec.with_fixture do |ruby|
      info = RubyInstallationSpec::Info.current
      extensions = Dir.glob(File.join(info.archdir.not_nil!, "**", "*.#{info.dlext}"))
      shared = File.join(info.libdir.to_s, info.libruby_so.to_s)
      libraries = ruby.installation.libraries

      ([info.ruby.not_nil!] + extensions).each { |path| libraries.should contain(path) }
      libraries.includes?(shared).should eq(info.enable_shared == "yes")
    end
  end

  it "names the shared library only when Ruby was built with one" do
    RubyInstallationSpec.with_fixture do |ruby|
      File.write(File.join(ruby.root, "libruby.so"), "")
      library = File.join(ruby.root, "libruby.so")
      shared, unshared = %w[yes no].map do |enabled|
        RubyInstallationSpec::RubyInstallation.new(prefix: ruby.prefix, gem_dir: ruby.gem_dir,
          info: RubyInstallationSpec.info({"libdir" => JSON::Any.new(ruby.root), "libruby_so" => JSON::Any.new("libruby.so"),
                                           "enable_shared" => JSON::Any.new(enabled)}))
      end

      shared.libraries.should contain(library)
      unshared.libraries.should_not contain(library)
    end
  end

  it "hides the application's gems, keeping Ruby's default and bundled gems" do
    RubyInstallationSpec.with_fixture do |ruby|
      ruby.installation.denied.sort.should eq([
        File.join(ruby.gem_dir, "gems", "rspec-core-3.13.0"),
        File.join(ruby.extensions, "rspec-core-3.13.0", "native.so"),
        File.join(ruby.gem_dir, "plugins", "rspec-core_plugin.rb"),
        File.join(ruby.gem_dir, "cache"),
        ruby.bundle,
      ].sort)
    end
  end

  it "hides Bundler's git checkouts" do
    RubyInstallationSpec.with_fixture do |ruby|
      FileUtils.mkdir_p(File.join(ruby.gem_dir, "bundler", "gems", "private-abc123"))

      ruby.installation.denied.should contain(File.join(ruby.gem_dir, "bundler"))
    end
  end

  it "builds a gem directory with only Ruby's bundled gems, once" do
    RubyInstallationSpec.with_fixture do |ruby|
      FileUtils.mkdir_p(File.join(ruby.extensions, "csv-3.3.5"))
      cache = File.join(ruby.root, "cache-dir")
      installation = ruby.installation

      view = installation.ruby_gems(cache)

      Dir.children(File.join(view, "specifications")).should eq(["csv-3.3.5.gemspec"])
      File.readlink(File.join(view, "gems", "csv-3.3.5")).should eq(File.join(ruby.gem_dir, "gems", "csv-3.3.5"))
      File.symlink?(File.join(view, ruby.extensions.lchop(File.join(ruby.gem_dir, "")), "csv-3.3.5")).should be_true
      Dir.exists?(File.join(view, "gems", "rspec-core-3.13.0")).should be_false
      installation.ruby_gems(cache).should eq(view)
    end
  end

  it "reads the bundled gems Ruby lists" do
    RubyInstallationSpec.with_fixture do |ruby|
      FileUtils.mkdir_p(File.join(ruby.root, "gems"))
      File.write(File.join(ruby.root, "gems", "bundled_gems"),
        "# comment\n\nminitest 5.25.0 https://example.com\ncsv 3.3.5\n")
      installation = ruby.installation(RubyInstallationSpec.info({"srcdir" => JSON::Any.new(ruby.root)}))

      installation.ruby_gem?("minitest").should be_true
      installation.ruby_gem?("rspec-core").should be_false
    end
  end

  it "keeps the gems Ruby bundled before Gem::BUNDLED_GEMS lists them, without Ruby's source" do
    RubyInstallationSpec.with_fixture do |ruby|
      # The Ruby ruby_llm's own specs run on.
      installation = ruby.installation(RubyInstallationSpec.info({
        "srcdir" => JSON::Any.new(nil), "version" => JSON::Any.new("4.0.0"),
        "bundled_gems_since" => JSON::Any.new([JSON::Any.new("csv")]),
      }))
      ruby.install("prime", "0.1.4")
      ruby.install("minitest", "5.25.4")

      installation.denied.should_not contain(File.join(ruby.gem_dir, "gems", "prime-0.1.4"))
      installation.denied.should_not contain(File.join(ruby.gem_dir, "gems", "minitest-5.25.4"))
      installation.denied.should contain(File.join(ruby.gem_dir, "gems", "rspec-core-3.13.0"))
      installation.ruby_gem?("matrix").should be_true
    end
  end

  it "keeps only the gems the running Ruby bundles, without its source" do
    RubyInstallationSpec.with_fixture do |ruby|
      installation = ruby.installation(RubyInstallationSpec.info({
        "srcdir" => JSON::Any.new(nil), "version" => JSON::Any.new("3.3.5"),
        "bundled_gems_since" => JSON::Any.new([] of JSON::Any),
      }))
      ruby.install("repl_type_completor", "0.1.9")

      installation.ruby_gem?("repl_type_completor").should be_false
      installation.ruby_gem?("prime").should be_true
      installation.denied.should contain(File.join(ruby.gem_dir, "gems", "repl_type_completor-0.1.9"))
    end
  end

  it "keeps the gems a Ruby version bundles from its first release" do
    RubyInstallationSpec.with_fixture do |ruby|
      installation = ruby.installation(RubyInstallationSpec.info({
        "srcdir" => JSON::Any.new(nil), "version" => JSON::Any.new("3.4.0"),
        "bundled_gems_since" => JSON::Any.new([] of JSON::Any),
      }))

      installation.ruby_gem?("repl_type_completor").should be_true
      installation.ruby_gem?("readline").should be_false
    end
  end

  it "falls back to the gems Ruby moved from default to bundled" do
    RubyInstallationSpec.require_ruby!
    since = RubyInstallationSpec::Info.current.bundled_gems_since
    pending!("this Ruby has no Gem::BUNDLED_GEMS") if since.empty?

    RubyInstallationSpec.with_fixture do |ruby|
      installation = ruby.installation(RubyInstallationSpec.info({"srcdir" => JSON::Any.new(nil)}))

      installation.ruby_gem?(since.first).should be_true
    end
  end
end
