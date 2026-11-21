# ported from spec/ruby_llm/sandbox/landlock_spec.rb @ ruby_llm 2.2.3
require "../spec_helper"
require "file_utils"

class LandlockSpecSrvSandbox < CrystalLLM::MXC::Sandbox
  readable "/srv"
end

# Runs the block in a fresh directory, real path resolved, removed after.
private def with_root(&)
  root = File.tempname("crystal_llm-landlock-spec")
  Dir.mkdir(root)
  root = File.realpath(root)
  begin
    yield root
  ensure
    FileUtils.rm_rf(root)
  end
end

private def tree(root : String, *directories : String) : Nil
  directories.each { |directory| Dir.mkdir_p(File.join(root, directory)) }
end

private def policy(sandbox : CrystalLLM::MXC::Sandbox) : CrystalLLM::MXC::Sandbox
  CrystalLLM::Sandbox::Landlock.policy(sandbox)
end

describe CrystalLLM::Sandbox::Landlock do
  it "grants the entries around a denied path instead of the folder holding it" do
    with_root do |root|
      path = ->(relative : String) { File.join(root, relative) }
      tree(root, "ruby/gems/rspec", "ruby/gems/csv", "ruby/lib", "work")
      sandbox = CrystalLLM::MXC::Sandbox.new(readable: [path.call("ruby")], writable: [path.call("work")],
        denied: [path.call("ruby/gems/rspec")])

      result = policy(sandbox)

      result.readable.should eq([path.call("ruby/gems/csv"), path.call("ruby/lib")])
      result.writable.should eq([path.call("work")])
      result.denied.should be_empty
      result.backend.should eq("landlock")
    end
  end

  it "keeps denied paths outside every grant, and drops grants inside denied ones" do
    with_root do |root|
      tree(root, "ruby/lib", "gems/app")
      sandbox = CrystalLLM::MXC::Sandbox.new(readable: [File.join(root, "ruby"), File.join(root, "gems/app")],
        denied: [File.join(root, "gems")])

      result = policy(sandbox)

      result.readable.should eq([File.join(root, "ruby")])
      result.denied.should eq([File.join(root, "gems")])
    end
  end

  it "leaves out links that lead to a denied path" do
    with_root do |root|
      tree(root, "ruby/gems/rspec", "ruby/lib")
      File.symlink(File.join(root, "ruby/gems/rspec"), File.join(root, "ruby/rspec"))
      sandbox = CrystalLLM::MXC::Sandbox.new(readable: [File.join(root, "ruby")],
        denied: [File.join(root, "ruby/gems/rspec")])

      policy(sandbox).readable.should eq([File.join(root, "ruby/lib")])
    end
  end

  it "leaves out a link to a folder that holds a denied path outside every grant" do
    with_root do |root|
      tree(root, "app/public", "other/secret")
      File.symlink(File.join(root, "other"), File.join(root, "app/link"))
      File.write(File.join(root, "app/key"), "x")
      sandbox = CrystalLLM::MXC::Sandbox.new(readable: [File.join(root, "app")],
        denied: [File.join(root, "app/key"), File.join(root, "other/secret")])

      result = policy(sandbox)

      result.readable.should eq([File.join(root, "app/public")])
      result.denied.should eq([File.join(root, "other/secret")])
    end
  end

  it "finds a denied path named through a link inside the grant it leads to" do
    with_root do |root|
      tree(root, "real/keep", "real/secret")
      File.symlink(File.join(root, "real"), File.join(root, "alias"))
      sandbox = CrystalLLM::MXC::Sandbox.new(readable: [File.join(root, "real")],
        denied: [File.join(root, "alias/secret")])

      result = policy(sandbox)

      result.readable.should eq([File.join(root, "real/keep")])
      result.denied.should be_empty
    end
  end

  it "splits a grant named through a link" do
    with_root do |root|
      tree(root, "real/keep", "real/secret")
      File.symlink(File.join(root, "real"), File.join(root, "alias"))
      sandbox = CrystalLLM::MXC::Sandbox.new(readable: [File.join(root, "alias")],
        denied: [File.join(root, "real/secret")])

      policy(sandbox).readable.should eq([File.join(root, "real/keep")])
    end
  end

  it "refuses a denied path named through a link into a writable one" do
    with_root do |root|
      tree(root, "work")
      File.symlink(File.join(root, "work"), File.join(root, "alias"))
      sandbox = CrystalLLM::MXC::Sandbox.new(writable: [File.join(root, "work")],
        denied: [File.join(root, "alias/secret")])

      expect_raises(CrystalLLM::ConfigurationError, /Landlock cannot hide/) { policy(sandbox) }
    end
  end

  it "keeps a denied path that does not exist yet, under the folder it leads to" do
    with_root do |root|
      tree(root, "real")
      File.symlink(File.join(root, "real"), File.join(root, "alias"))
      sandbox = CrystalLLM::MXC::Sandbox.new(denied: [File.join(root, "alias/later/secret")])

      policy(sandbox).denied.should eq([File.join(root, "real/later/secret")])
    end
  end

  it "drops a writable path that is itself denied" do
    with_root do |root|
      tree(root, "work")
      sandbox = CrystalLLM::MXC::Sandbox.new(writable: [File.join(root, "work")], denied: [File.join(root, "work")])

      result = policy(sandbox)

      result.writable.should be_empty
      result.denied.should be_empty
    end
  end

  it "drops a file a denied path sits under" do
    with_root do |root|
      File.write(File.join(root, "notes"), "x")
      sandbox = CrystalLLM::MXC::Sandbox.new(readable: [File.join(root, "notes")],
        denied: [File.join(root, "notes/secret")])

      policy(sandbox).readable.should be_empty
    end
  end

  it "expands a home-relative path" do
    with_root do |root|
      tree(root, "home")
      home = ENV["HOME"]?
      ENV["HOME"] = File.join(root, "home")
      begin
        sandbox = CrystalLLM::MXC::Sandbox.new(denied: ["~/secret"])

        policy(sandbox).denied.should eq([File.join(root, "home/secret")])
      ensure
        home ? (ENV["HOME"] = home) : ENV.delete("HOME")
      end
    end
  end

  it "leaves out a broken link beside a denied path" do
    with_root do |root|
      tree(root, "ruby/gems", "ruby/lib")
      File.symlink(File.join(root, "ruby/gems"), File.join(root, "ruby/loop"))
      File.symlink(File.join(root, "ruby/one"), File.join(root, "ruby/two"))
      File.symlink(File.join(root, "ruby/two"), File.join(root, "ruby/one"))
      sandbox = CrystalLLM::MXC::Sandbox.new(readable: [File.join(root, "ruby")], denied: [File.join(root, "ruby/gems")])

      policy(sandbox).readable.should eq([File.join(root, "ruby/lib")])
    end
  end

  it "refuses a denied path inside a writable one, which Landlock cannot split" do
    with_root do |root|
      tree(root, "work/secret")
      sandbox = CrystalLLM::MXC::Sandbox.new(writable: [File.join(root, "work")],
        denied: [File.join(root, "work/secret")])

      expect_raises(CrystalLLM::ConfigurationError, /Landlock cannot hide .*secret inside the writable .*work/) do
        policy(sandbox)
      end
    end
  end

  it "keeps the sandbox, changing only a copy" do
    with_root do |root|
      sandbox = LandlockSpecSrvSandbox.new.with_denied(File.join(root, "ruby/gems/rspec"))

      result = policy(sandbox)

      result.should be_a(LandlockSpecSrvSandbox)
      result.should_not be(sandbox)
      {sandbox.backend, sandbox.denied}.should eq({CrystalLLM::MXC.config.backend, [File.join(root, "ruby/gems/rspec")]})
    end
  end

  it "keeps the rest of the policy" do
    with_root do |root|
      sandbox = CrystalLLM::MXC::Sandbox.new(readable: [root], env: {"LANG" => "C.UTF-8"}, directory: root,
        timeout: 30, limits: {cpu_time: 60}, priority: :low)

      result = policy(sandbox)

      {result.env, result.directory, result.timeout, result.limits, result.priority, result.network}
        .should eq({ {"LANG" => "C.UTF-8"}, root, 30.0, {"cpu_time" => 60.0}, "low", false })
    end
  end
end
