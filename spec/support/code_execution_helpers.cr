# Helpers for the code execution specs: chats on the scripted provider (see
# chat_helpers.cr) in a context whose sandbox is the one given, and the
# parts of a `run_code` result.
require "file_utils"
require "./chat_helpers"
require "./fake_sandbox"

module CodeExecutionSpec
  alias Handler = FakeSandbox::Handler

  FIXTURE_PNG = File.expand_path("../fixtures/ruby.png", __DIR__)

  # A context whose sandbox is *sandbox*, with packages under *cache_dir*.
  def self.context(sandbox : CrystalLLM::Sandbox::Value, cache_dir : String? = nil,
                   instrumenter : CrystalLLM::Instrumenter? = nil) : CrystalLLM::Context
    ChatSpec.script if CrystalLLM.config.fake_api_key.nil?
    CrystalLLM.context do |config|
      config.sandbox = sandbox
      config.package_cache_dir = cache_dir if cache_dir
      config.instrumenter = instrumenter if instrumenter
    end
  end

  # A chat on the scripted provider whose sandbox is *sandbox*.
  def self.chat(sandbox : CrystalLLM::Sandbox::Value, cache_dir : String? = nil,
                instrumenter : CrystalLLM::Instrumenter? = nil) : CrystalLLM::Chat
    context(sandbox, cache_dir, instrumenter).chat(model: "scripted-1")
  end

  def self.tool(chat : CrystalLLM::Chat) : CrystalLLM::CodeExecution
    chat.tools["run_code"].as(CrystalLLM::CodeExecution)
  end

  # Runs *code* with the chat's `run_code` tool.
  def self.run_code(chat : CrystalLLM::Chat, code : String = "puts 1", language : String = "ruby") : CrystalLLM::ToolResult
    tool(chat).call(language: language, code: code)
  end

  # The report a run returned, parsed.
  def self.report(result : CrystalLLM::ToolResult) : JSON::Any
    JSON.parse(text(result))
  end

  # The report a run returned, as the model reads it.
  def self.text(result : CrystalLLM::ToolResult) : String
    case result
    when Array  then result.first.as(JSON::Any).as_s
    when String then result
    else             result.as(JSON::Any).as_s? || raise "No report in #{result.inspect}"
    end
  end

  # The files a run returned.
  def self.files(result : CrystalLLM::ToolResult) : Array(CrystalLLM::Attachment)
    result.is_a?(Array) ? result.compact_map(&.as?(CrystalLLM::Attachment)) : [] of CrystalLLM::Attachment
  end

  # The error a call returned instead of running, or nil.
  def self.error(result : CrystalLLM::ToolResult) : String?
    result.as?(JSON::Any).try(&.as_h?).try(&.["error"]?).try(&.as_s)
  end

  # A sandbox whose runs write *files* into their directory.
  def self.writing(files : Hash(String, String)) : FakeSandbox
    FakeSandbox.new(handler: Handler.new do |run|
      files.each do |name, content|
        path = File.join(run.directory.not_nil!, name)
        FileUtils.mkdir_p(File.dirname(path))
        File.write(path, content)
      end
      FakeSandbox.result(stdout: "done").as(CrystalLLM::Sandbox::Result)
    end)
  end

  def self.handler(&block : FakeSandbox::Run -> CrystalLLM::Sandbox::Result) : Handler
    block
  end

  # A temporary directory, its real path, removed after the block.
  def self.with_directory(prefix : String = "crystal_llm-code-spec", &)
    directory = File.tempname(prefix)
    Dir.mkdir(directory)
    directory = File.realpath(directory)
    begin
      yield directory
    ensure
      FileUtils.rm_rf(directory)
    end
  end

  def self.attachment(content : String, filename : String) : CrystalLLM::Attachment
    CrystalLLM::Attachment.new(IO::Memory.new(content), filename: filename)
  end

  # The files under *directory*, relative to it, sorted.
  def self.files_in(directory : String) : Array(String)
    Dir.glob(File.join(directory, "**", "*"), match: File::MatchOptions::DotFiles)
      .select { |path| File.file?(path) }.map(&.lchop(File.join(directory, ""))).sort
  end

  # An instrumenter that keeps the payload of every event, by name.
  class Recorder < CrystalLLM::Instrumenter
    getter events = [] of {String, CrystalLLM::Support::Instrumentation::Payload}

    def instrument(name : String, payload : CrystalLLM::Support::Instrumentation::Payload,
                   &block : CrystalLLM::Support::Instrumentation::Payload -> T) : T forall T
      result = block.call(payload)
      @events << {name, payload.dup}
      result
    end

    def payloads(name : String = "code_execution.crystal_llm") : Array(CrystalLLM::Support::Instrumentation::Payload)
      events.select { |(event, _)| event == name }.map(&.[1])
    end
  end
end
