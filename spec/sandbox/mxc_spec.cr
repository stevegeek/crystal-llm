# ported from spec/ruby_llm/sandbox/mxc_spec.rb @ ruby_llm 2.3.0
#
# These examples start real sandboxes on CRYSTAL_LLM_SANDBOX_BACKEND
# (Bubblewrap unless it names another), and are pending where it cannot
# run. The examples that run code through `Chat#with_code_execution` chat on
# the scripted provider (`ChatSpec.script`). Ruby is the one the PATH finds
# (see `CodeExecution::RubyInstallation`), and "hides the application's
# gems" hides a gem installed with it that is neither a default nor a
# bundled gem, where ruby_llm hides rspec-core, which the running spec
# loaded. "installs declared gems once, with only RubyGems reachable"
# installs from rubygems.org, so it runs only with CRYSTAL_LLM_LIVE_NETWORK=1
# and outside the spec network namespace (CRYSTAL_LLM_SPEC_NETNS=0).
require "../spec_helper"
require "../support/fake_sandbox"
require "../support/code_execution_helpers"
require "file_utils"

private def sandbox : CrystalLLM::Sandbox::Runner
  CrystalLLM::Sandbox.resolve(CrystalLLM::MXC::Sandbox, backend: SandboxBackend.name).not_nil!
end

private def with_directory(&)
  directory = File.tempname("crystal_llm-mxc-spec")
  Dir.mkdir(directory)
  directory = File.realpath(directory)
  begin
    yield directory
  ensure
    FileUtils.rm_rf(directory)
  end
end

describe CrystalLLM::Sandbox::MXC do
  it "runs here, on the configured backend" do
    SandboxBackend.require!

    sandbox.supported?.should be_true
    sandbox.reason.should be_nil
    sandbox.backend.should eq(SandboxBackend.name)
  end

  it "runs a command with the paths, directory, and environment it is given" do
    SandboxBackend.require!
    with_directory do |directory|
      result = sandbox.run(%(echo "$GREETING" > out.txt; cat out.txt), writable: [directory], directory: directory,
        env: {"GREETING" => "hello"}, timeout: 10)

      result.exit_code.should eq(0)
      result.stdout.should eq("hello\n")
      File.read(File.join(directory, "out.txt")).should eq("hello\n")
    end
  end

  it "yields each line of output as it arrives, and still returns all of it" do
    SandboxBackend.require!
    lines = [] of String
    command = %(printf "one\\ntw"; sleep 0.3; printf "o\\n"; echo oops >&2; printf end)
    result = sandbox.run(command, timeout: 10) { |line| lines << line }

    lines.sort.should eq(["end", "one\n", "oops\n", "two\n"])
    lines.first.should eq("one\n")
    result.stdout.should eq("one\ntwo\nend")
    result.exit_code.should eq(0)
  end

  it "cannot read the project or the home directory" do
    SandboxBackend.require!
    project = File.expand_path("../../shard.yml", __DIR__)
    home = Path.home.to_s
    code = %((cat #{Process.quote(project)} >/dev/null 2>&1 && echo readable) || echo unreadable; ) +
           %((ls #{Process.quote(home)} >/dev/null 2>&1 && echo listed) || echo hidden)

    output = sandbox.run(code, timeout: 10).stdout.lines

    File.exists?(project).should be_true
    output.should eq(%w[unreadable hidden])
  end

  it "has no network" do
    SandboxBackend.require!
    output = sandbox.run("curl -sS --max-time 5 https://example.com >/dev/null 2>&1; echo $?", timeout: 15).stdout

    output.strip.should_not eq("0")
  end

  it "stops a command that runs past its timeout" do
    SandboxBackend.require!
    result = CrystalLLM::Sandbox.resolve(CrystalLLM::MXC::Sandbox.new(timeout: 1), backend: SandboxBackend.name)
      .not_nil!.run("sleep 5", timeout: 1)

    result.timed_out?.should be_true
    result.exit_code.should be_nil
  end

  describe "running code" do
    it "reports the output of running code as progress" do
      SandboxBackend.require!
      reported = [] of String
      tool = MXCSpecCode.tool
      listener = ->(progress : CrystalLLM::Progress) { reported << progress.message.to_s; nil }
      CrystalLLM::Support::ProgressReporter.listen(listener) do
        tool.call(language: "shell", code: "echo first; sleep 0.4; echo second")
      end

      reported.should eq(%w[first second])
    end

    it "runs Ruby with the PATH's Ruby, without the application's Bundler environment" do
      MXCSpecCode.ruby!
      output = MXCSpecCode.report(MXCSpecCode.run_code("puts RUBY_VERSION, ENV.keys.grep(/BUNDLE|RUBYOPT|RUBYLIB|GEM_/).inspect"))

      output["exit_code"].should eq(0)
      output["stdout"].should eq("#{CrystalLLM::CodeExecution::RubyInstallation::Info.current.version}\n[]\n")
    end

    it "loads the standard library and the bundled gems" do
      MXCSpecCode.ruby!
      output = MXCSpecCode.report(MXCSpecCode.run_code(%(require 'json'; require 'csv'; puts CSV.generate_line([JSON.generate([1, 2])]))))

      output["stdout"].should eq(%("[1,2]"\n))
    end

    it "loads the gems Ruby has bundled for longest" do
      MXCSpecCode.ruby!
      output = MXCSpecCode.report(MXCSpecCode.run_code("require 'prime'; require 'matrix'; p Prime.first(3), Matrix[[1, 2]].column_count"))

      output["stdout"].should eq("[2, 3, 5]\n2\n")
    end

    it "hides the application's gems" do
      MXCSpecCode.ruby!
      name, files = MXCSpecCode.application_gem || pending!("no gem of its own is installed with the PATH's Ruby")
      code = <<-RUBY
        begin
          require #{name.inspect}
          puts 'loaded'
        rescue LoadError
          puts 'missing'
        end
        begin
          puts Dir.children(#{files.inspect}).size
        rescue SystemCallError
          puts 0
        end
        RUBY

      MXCSpecCode.report(MXCSpecCode.run_code(code))["stdout"].should eq("missing\n0\n")
      Dir.children(files).should_not be_empty
    end

    it "returns the files the code writes, without following links" do
      MXCSpecCode.ruby!
      result = MXCSpecCode.run_code("File.write('hello.txt', 'hi')\nFile.symlink('/etc/hostname', 'host.txt')")

      MXCSpecCode.report(result)["files"].should eq(JSON.parse(%(["hello.txt"])))
      CodeExecutionSpec.files(result).map(&.content).should eq(["hi"])
    end

    it "gives the code read-only copies of the conversation files" do
      MXCSpecCode.ruby!
      chat = MXCSpecCode.chat
      chat.add_message(role: :user, content: "Data", attachments: [CodeExecutionSpec.attachment("1,2", "data.csv")])
      output = MXCSpecCode.report(MXCSpecCode.run_code(
        "puts File.read('attachments/data.csv'); File.write('attachments/data.csv', 'x')", chat: chat))

      output["stdout"].should eq("1,2\n")
      output["stderr"].as_s.should match(/Read-only file system|Operation not permitted|Permission denied/)
    end

    it "runs shell scripts" do
      SandboxBackend.require!
      MXCSpecCode.report(MXCSpecCode.run_code("echo $((6 * 7))", "shell"))["stdout"].should eq("42\n")
    end

    it "runs Python when the sandbox has it" do
      SandboxBackend.require!
      tool = MXCSpecCode.tool(languages: %i[ruby python])
      pending!("python3 is not available in the sandbox") unless tool.languages.includes?("python")

      MXCSpecCode.report(tool.call(language: "python", code: "print(6 * 7)"))["stdout"].should eq("42\n")
    end

    it "runs JavaScript when node is on the PATH, wherever it is installed" do
      SandboxBackend.require!
      pending!("node is not available") unless CrystalLLM::CodeExecution::NodeInstallation.current.bin_dir
      tool = MXCSpecCode.tool(languages: %i[javascript])

      output = MXCSpecCode.report(tool.call(language: "javascript", code: %(require("fs").writeFileSync("n.txt", String(6 * 7)))))

      output["exit_code"].should eq(0)
      output["files"].should eq(JSON.parse(%(["n.txt"])))
    end

    it "stops code that runs past its timeout" do
      SandboxBackend.require!
      tool = MXCSpecCode.tool(sandbox: CrystalLLM::MXC::Sandbox.new(timeout: 1))

      MXCSpecCode.report(tool.call(language: "shell", code: "sleep 5"))["error"]
        .should eq("The code ran past its time limit and was stopped")
    end

    it "runs LibreOffice, Poppler, and fontconfig with a writable home and cache" do
      SandboxBackend.require!
      pending!("LibreOffice writes to /tmp, which Landlock leaves out") if SandboxBackend.landlock?
      probe = MXCSpecCode.report(MXCSpecCode.run_code(
        %(for tool in soffice pdftoppm fc-list; do command -v "$tool" || echo missing; done), "shell"))
      probe["exit_code"].should eq(0)
      missing = probe["stdout"].as_s.includes?("missing")
      pending!("LibreOffice and Poppler are not available in the sandbox") if missing

      result = MXCSpecCode.run_code(<<-SH, "shell")
        printf 'Quarterly report' > report.txt
        soffice --headless --convert-to pdf report.txt >/dev/null 2>&1
        pdftoppm -png -r 50 report.pdf page
        rm report.txt
        fc-list | wc -l
        SH

      MXCSpecCode.report(result)["stdout"].as_s.to_i.should be > 0
      CodeExecutionSpec.files(result).map(&.filename).should eq(%w[page-1.png report.pdf])
    end

    it "reads the sandbox's readable paths and the mounted directories" do
      MXCSpecCode.ruby!
      CodeExecutionSpec.with_directory do |skill|
        File.write(File.join(skill, "hello.rb"), %(puts "from the skill"))
        tool = CrystalLLM::CodeExecution.new(sandbox: sandbox, skills: -> { {"skills/hello" => skill} })

        MXCSpecCode.report(tool.call(language: "ruby", code: "load 'skills/hello/hello.rb'"))["stdout"]
          .should eq("from the skill\n")
        readable = MXCSpecCode.tool(sandbox: CrystalLLM::MXC::Sandbox.new(readable: [skill]))
        MXCSpecCode.report(readable.call(language: "ruby", code: "puts File.read(#{File.join(skill, "hello.rb").inspect})"))["stdout"]
          .should eq(%(puts "from the skill"\n))
      end
    end

    it "installs declared gems once, with only RubyGems reachable" do
      SandboxBackend.require!({allow: CrystalLLM::CodeExecution::Packages::REGISTRIES["ruby"]})
      MXCSpecCode.ruby!
      unless ENV["CRYSTAL_LLM_LIVE_NETWORK"]? == "1"
        pending!("installs from rubygems.org: run with CRYSTAL_LLM_LIVE_NETWORK=1 CRYSTAL_LLM_SPEC_NETNS=0")
      end

      cache_dir = File.tempname("crystal_llm-packages-spec")
      Dir.mkdir_p(cache_dir)
      begin
        ChatSpec.script
        chat = CrystalLLM.context do |config|
          config.sandbox = CrystalLLM::MXC::Sandbox
          config.sandbox_backend = SandboxBackend.name
          config.package_cache_dir = cache_dir
        end.chat(model: "scripted-1")
        code = "require 'rainbow'; puts Gem.loaded_specs.fetch('rainbow').version"
        output = MXCSpecCode.report(MXCSpecCode.tool(chat, gems: ["rainbow"]).call(language: "ruby", code: code))

        output["exit_code"].should eq(0)
        Dir.glob(File.join(cache_dir, "ruby-*.ready")).size.should eq(1)
      ensure
        FileUtils.rm_rf(cache_dir)
      end
    end

    it "runs an approved escalation in the sandbox it names, starting in its directory" do
      MXCSpecCode.ruby!
      CodeExecutionSpec.with_directory do |project|
        MXCSpecCode::WorkspaceSandbox.directory project
        MXCSpecCode::WorkspaceSandbox.writable project
        chat = MXCSpecCode.chat
        tool = MXCSpecCode.tool(chat, escalate_to: [MXCSpecCode::WorkspaceSandbox])
        code = "File.write('notes.txt', 'kept'); File.write(File.join(ENV['RUN_DIR'], 'out.txt'), Dir.pwd)"
        call = CrystalLLM::ToolCall.new(id: "call_1", name: "run_code",
          arguments: {"language" => JSON::Any.new("ruby"), "code" => JSON::Any.new(code),
                      "sandbox" => JSON::Any.new("workspace")})
        chat.add_message(role: :assistant, content: "", tool_calls: [call])

        default = MXCSpecCode.report(MXCSpecCode.run_code(
          "File.write(#{File.join(project, "x").inspect}, 'x') rescue puts 'refused'", chat: chat))
        chat.approve("call_1")
        result = tool.call(language: "ruby", code: code, sandbox: "workspace", tool_call: call)

        default["stdout"].should eq("refused\n")
        MXCSpecCode.report(result)["exit_code"].should eq(0)
        File.read(File.join(project, "notes.txt")).should eq("kept")
        CodeExecutionSpec.files(result).map { |file| {file.filename, file.content} }.should eq([{"out.txt", project}])
      end
    end
  end
end

# Chats whose code runs in a real sandbox on the configured backend.
module MXCSpecCode
  class WorkspaceSandbox < CrystalLLM::MXC::Sandbox
  end

  def self.chat : CrystalLLM::Chat
    ChatSpec.script
    CrystalLLM.context do |config|
      config.sandbox = CrystalLLM::MXC::Sandbox
      config.sandbox_backend = SandboxBackend.name
    end.chat(model: "scripted-1")
  end

  def self.tool(chat : CrystalLLM::Chat = self.chat, **options) : CrystalLLM::CodeExecution
    chat.with_code_execution(**options).tools["run_code"].as(CrystalLLM::CodeExecution)
  end

  def self.run_code(code : String, language : String = "ruby", *, chat : CrystalLLM::Chat = self.chat) : CrystalLLM::ToolResult
    tool(chat).call(language: language, code: code)
  end

  def self.report(result : CrystalLLM::ToolResult) : JSON::Any
    CodeExecutionSpec.report(result)
  end

  # Marks the example pending unless the backend runs here and the PATH
  # has a Ruby.
  def self.ruby! : Nil
    SandboxBackend.require!
    pending!("ruby is not on the PATH") unless CrystalLLM::CodeExecution::RubyInstallation::Info.current.prefix
  end

  # A gem installed with the PATH's Ruby that is neither a default nor a
  # bundled gem, with a file to require: its name and its files.
  def self.application_gem : {String, String}?
    installation = CrystalLLM::CodeExecution::RubyInstallation.current
    gem_dir = installation.info.gem_dir || return
    Dir.glob(File.join(gem_dir, "specifications", "*.gemspec")).sort.each do |path|
      stub = CrystalLLM::CodeExecution::RubyInstallation::Stub.read(path)
      next if installation.ruby_gem?(stub.name)

      files = File.join(gem_dir, "gems", stub.full_name)
      return {stub.name, files} if File.file?(File.join(files, "lib", "#{stub.name}.rb"))
    end
    nil
  end
end
