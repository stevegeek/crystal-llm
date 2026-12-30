# ported from spec/ruby_llm/chat_code_execution_spec.rb @ ruby_llm 2.3.0
# ruby_llm chats on OpenAI and stubs `provider.complete`; here chats run on
# the scripted provider (`ChatSpec.script`). Stubs become subclasses: a
# FakeSandbox that never treats a command as a language check, a ledger
# that fails, and a provider that refuses zip files where ruby_llm renders
# for Anthropic, which refuses them. Instrumentation payloads are read from
# a recording instrumenter, the private helpers ruby_llm reaches with
# `send` through methods this spec adds to Chat, and the limits ruby_llm
# stubs as constants through `CodeExecution.max_files`, `.max_output`, and
# `.max_model_text`.
# "running code locally", live upstream, runs on the recorded responses
# (`RecordedChat`) and a real sandbox, and is pending where none can start.
# Not ported: "adds no entry for a sandbox class without a name", since
# every Crystal class has a name.

require "./spec_helper"
require "./support/code_execution_helpers"
require "./support/recorded_chat"

module ChatCodeExecutionSpec
  # A sandbox that runs every command as code, language checks included.
  class Unchecking < FakeSandbox
    def check?(command : Array(String)) : Bool
      false
    end
  end

  class CountingSandbox < FakeSandbox
    class_property checks = 0

    def run(command : Array(String), *, timeout : Float64, readable : Array(String), writable : Array(String),
            denied : Array(String), directory : String?, env : Hash(String, String),
            network : CrystalLLM::Sandbox::Network?, on_line : Proc(String, Nil)?) : CrystalLLM::Sandbox::Result
      @@checks += 1
      super
    end
  end

  class AbleSandbox < FakeSandbox
  end

  class UnableSandbox < FakeSandbox
    def initialize
      super(missing: %w[ruby sh])
    end
  end

  class OtherSandbox < FakeSandbox
  end

  class LetGoSandbox < FakeSandbox
  end

  # A result with only what a sandbox must report.
  class PlainResult
    include CrystalLLM::Sandbox::Result

    getter stdout : String = "hi"
    getter stderr : String = ""
    getter exit_code : Int32? = 0
    getter? timed_out : Bool = false
  end

  class CodeSandbox < CrystalLLM::MXC::Sandbox
  end

  class OwnRunCode < CrystalLLM::Tool
    def self.tool_name : String
      "run_code"
    end

    def execute
      "mine"
    end
  end

  class Person
    include CrystalLLM::Accounting::Usage::Owner
  end

  class FailingLedger < CrystalLLM::Accounting::Usage::Ledger
    def record(entry : CrystalLLM::Accounting::Usage::Entry) : Nil
      raise "ledger down"
    end
  end

  # The fake wire format, refusing zip files, as Anthropic does.
  class ZiplessChat < FakeLLM::Chat
    def supported_attachment?(attachment : CrystalLLM::Attachment) : Bool
      attachment.mime_type != "application/zip"
    end

    def render_payload(messages : Array(CrystalLLM::Message), *, tools : ToolSet, temperature : Float64?,
                       model : CrystalLLM::Model, stream : Bool = false, max_output_tokens : Int64? = nil,
                       schema : Payload? = nil, thinking : CrystalLLM::Thinking::Config? = nil,
                       citations : Bool = false, caching : Caching = nil, tool_prefs : Payload? = nil) : Payload
      messages.each do |message|
        message.attachments.each do |attachment|
          raise CrystalLLM::UnsupportedAttachmentError.new(attachment.mime_type) unless supported_attachment?(attachment)
        end
      end
      payload = super
      payload["files"] = json_value(messages.flat_map(&.attachments).map do |attachment|
        {filename: attachment.filename, type: attachment.type, text: attachment.image? ? nil : attachment.content}
      end)
      payload
    end
  end

  class Zipless < CrystalLLM::Provider
    protocol :chat, ZiplessChat

    def api_base : String
      configured_api_base("fake_api_base", "http://127.0.0.1:9/v1", endpoints: /\/chat\z/)
    end

    def headers : Hash(String, String)
      {} of String => String
    end
  end

  # A chat on a provider that refuses zip files.
  def self.zipless_chat(sandbox : CrystalLLM::Sandbox::Value) : CrystalLLM::Chat
    ChatSpec.configure
    CrystalLLM::Provider.register(:zipless, Zipless)
    zipless = CrystalLLM::Model.new(JSON.parse(%({"id": "zipless-1", "name": "zipless-1", "provider": "zipless",
      "modalities": {"input": ["text", "image", "pdf"], "output": ["text"]}})).as_h)
    CrystalLLM.config.model_registry_store = ChatSpec::RegistryStore.new([zipless])
    CrystalLLM::Models.reset!
    CrystalLLM.context { |config| config.sandbox = sandbox }.chat(model: "zipless-1", provider: :zipless)
  end

  def self.tool_call(code : String, language : String = "ruby", id : String = "call_1") : CrystalLLM::ToolCall
    CrystalLLM::ToolCall.new(id: id, name: "run_code",
      arguments: {"language" => JSON::Any.new(language), "code" => JSON::Any.new(code)})
  end

  def self.call_message(call : CrystalLLM::ToolCall) : CrystalLLM::Message
    CrystalLLM::Message.new(role: :assistant, content: "", tool_calls: [call])
  end

  def self.binary(content : String) : CrystalLLM::Attachment
    CrystalLLM::Attachment.new(IO::Memory.new(content), filename: "report.bin")
  end

  def self.returned(id : String, *files : CrystalLLM::Attachment) : Array(CrystalLLM::Message)
    call = CrystalLLM::ToolCall.new(id: id, name: "run_code", arguments: {} of String => JSON::Any)
    [CrystalLLM::Message.new(role: :assistant, content: "", tool_calls: [call]),
     CrystalLLM::Message.new(role: :tool, content: "ran", tool_call_id: id, attachments: files.to_a)]
  end

  def self.usage(chat : CrystalLLM::Chat) : CrystalLLM::Accounting::Usage::Entry
    chat.usage_entries.find! { |entry| entry.operation == "code_execution" }
  end

  def self.seconds(entry : CrystalLLM::Accounting::Usage::Entry) : Float64
    entry.tokens.server_tool_use.not_nil!["code_execution_seconds"].as(Float64)
  end

  # Runs one model turn that calls run_code once.
  def self.run_one_call(chat : CrystalLLM::Chat) : Nil
    call = tool_call("puts 1")
    ChatSpec.script(call_message(call), ChatSpec.answer("done"))
    chat.ask("Run it")
  end

  def self.progress_of(sandbox : FakeSandbox, code : String = "puts 1") : Array(String)
    reported = [] of String
    tool = CodeExecutionSpec.tool(CodeExecutionSpec.chat(sandbox).with_code_execution)
    listener = ->(progress : CrystalLLM::Progress) { reported << progress.message.to_s; nil }
    CrystalLLM::Support::ProgressReporter.listen(listener) { tool.call(language: "ruby", code: code) }
    reported
  end

  def self.restoring_limits(&)
    yield
  ensure
    CrystalLLM::CodeExecution.max_files = CrystalLLM::CodeExecution::MAX_FILES
    CrystalLLM::CodeExecution.max_output = CrystalLLM::CodeExecution::MAX_OUTPUT
    CrystalLLM::CodeExecution.max_model_text = CrystalLLM::CodeExecution::MAX_MODEL_TEXT
  end

  def self.ruby! : Nil
    pending!("ruby is not on the PATH") unless CrystalLLM::CodeExecution::RubyInstallation::Info.current.prefix
  end
end

# ruby_llm's examples reach these private methods with `send`.
class CrystalLLM::Chat
  def code_execution_spec_handler : CrystalLLM::Protocol::UnsupportedAttachmentHandler?
    unsupported_attachment_handler
  end

  def code_execution_spec_view : Array(CrystalLLM::Message)
    preprocessed_messages
  end
end

private alias S = ChatCodeExecutionSpec
private alias CE = CodeExecutionSpec

private def described_in(chat : CrystalLLM::Chat, attachment : CrystalLLM::Attachment) : String
  chat.code_execution_spec_handler.not_nil!.call(attachment).not_nil!.content.to_s
end

describe CrystalLLM::Chat do
  describe "usage of a run" do
    it "adds an entry with the CPU seconds it used" do
      chat = CE.chat(FakeSandbox.new(handler: CE.handler { FakeSandbox.result(cpu_time: 1.25) })).with_code_execution

      S.run_one_call(chat)

      entry = S.usage(chat)
      entry.provider.should eq("sandbox")
      entry.model.should eq("FakeSandbox")
      entry.succeeded?.should be_true
      entry.tokens.server_tool_use.should eq({"code_execution_seconds" => 1.25})
    end

    it "falls back to the time the run took when the sandbox measures no CPU time" do
      chat = CE.chat(FakeSandbox.new).with_code_execution

      S.run_one_call(chat)

      S.seconds(S.usage(chat)).should be > 0
    end

    it "attributes the entry to the owner of the chat, also with concurrent tools" do
      owner = S::Person.new
      chat = CE.chat(FakeSandbox.new(handler: CE.handler { FakeSandbox.result(cpu_time: 1.25) }))
      chat.with_owner(owner).with_tool_options(concurrency: :fibers).with_code_execution

      S.run_one_call(chat)

      S.usage(chat).owner.should be(owner)
    end

    it "attributes the entry to the owner of the block" do
      owner = S::Person.new
      chat = CE.chat(FakeSandbox.new).with_code_execution

      CrystalLLM.with_owner(owner) { S.run_one_call(chat) }

      S.usage(chat).owner.should be(owner)
    end

    it "adds an entry for a run the sandbox broke" do
      chat = CE.chat(FakeSandbox.new(handler: CE.handler { raise "the sandbox broke" })).with_code_execution

      expect_raises(Exception, "the sandbox broke") { CE.run_code(chat) }

      entry = S.usage(chat)
      entry.failed?.should be_true
      S.seconds(entry).should be >= 0
    end

    it "adds an entry for a cancelled run" do
      chat = CE.chat(FakeSandbox.new(handler: CE.handler { raise CrystalLLM::CancelledError.new })).with_code_execution

      expect_raises(CrystalLLM::CancelledError) { CE.run_code(chat) }

      entry = S.usage(chat)
      entry.cancelled?.should be_true
      S.seconds(entry).should be >= 0
    end

    it "adds an entry with the seconds a run that timed out used" do
      sandbox = FakeSandbox.new(handler: CE.handler { FakeSandbox.result(timed_out: true, cpu_time: 3.5) })
      chat = CE.chat(sandbox).with_code_execution

      S.run_one_call(chat)

      S.seconds(S.usage(chat)).should eq(3.5)
    end

    # ruby_llm stubs Chat#add_usage_entry to raise; a tool outside a chat
    # records through the ledger, which raises here.
    it "never breaks the run when the entry cannot be written" do
      CrystalLLM::Accounting::Usage.ledger = S::FailingLedger.new
      tool = CrystalLLM::CodeExecution.new(sandbox: FakeSandbox.new)

      CE.report(tool.call(language: "ruby", code: "puts 1"))["exit_code"].should eq(0)
    end

    it "leaves what the chat cost alone" do
      chat = CE.chat(FakeSandbox.new).with_code_execution
      priced = CrystalLLM::Accounting::Usage::Entry.new(
        operation: :chat, provider: "scripted", model: chat.model.id, status: :succeeded,
        tokens: CrystalLLM::Tokens.new(input: 1000, output: 1000),
        cost: CrystalLLM::Cost.new(amounts: CrystalLLM::Cost::Amounts.new, reported: true, total: 0.5))
      chat.add_usage_entry(priced)

      CE.run_code(chat)

      chat.usage_entries.map(&.operation).should eq(%w[chat code_execution])
      chat.cost.total.should eq(0.5)
    end

    it "names the class configured for an MXC sandbox, not the wrapper around it" do
      tool = CE.tool(CE.chat(FakeSandbox.new).with_code_execution)

      tool.sandbox_class(CrystalLLM::Sandbox::MXC.new(S::CodeSandbox)).should eq("ChatCodeExecutionSpec::CodeSandbox")
      tool.sandbox_class(CrystalLLM::Sandbox::MXC.new(S::CodeSandbox.new)).should eq("ChatCodeExecutionSpec::CodeSandbox")
    end
  end

  describe "files a store refuses" do
    it "saves the rest and names the refused file, because the run already happened" do
      store = CrystalLLM::FileStore::Memory.new
      chat = CE.chat(CE.writing({"bad\nname.txt" => "x", "kept.txt" => "y"})).with_file_store(store).with_code_execution

      result = CE.report(CE.run_code(chat))

      store.list.map(&.path).should eq(["kept.txt"])
      result["unsaved_files"].should eq(JSON.parse(%(["bad\\nname.txt"])))
      result["files_error"].as_s.should contain("not a path")
    end
  end

  describe "a run after a file is saved" do
    it "lets a failing after_file_write callback through instead of calling the file unsaved" do
      chat = CE.chat(CE.writing({"kept.txt" => "y"})).with_file_store(CrystalLLM::FileStore::Memory.new)
        .with_code_execution
      chat.after_file_write { raise ArgumentError.new("callback failed") }

      expect_raises(ArgumentError, "callback failed") { CE.run_code(chat) }
    end
  end

  describe "describing attachments" do
    it "keeps the name a file arrived under, and says where a newer file of that name moved it" do
      chat = CE.chat(FakeSandbox.new).with_code_execution
      older = S.binary("old")
      chat.add_message(role: :user, content: "One", attachments: [older])
      described_in(chat, older).should contain("attachments/report.bin")

      newer = S.binary("new")
      chat.add_message(role: :user, content: "Two", attachments: [newer])

      described_in(chat, older).should contain("read it at attachments/report.bin.")
      described_in(chat, older).should_not contain("report-2.bin")
      described_in(chat, newer).should contain("read it at attachments/report.bin. " \
                                               "The earlier report.bin is now at attachments/report-2.bin.")
    end

    it "moves an earlier file once, to a name it keeps" do
      chat = CE.chat(FakeSandbox.new).with_code_execution
      files = %w[one two three].map { |content| S.binary(content) }
      files.each { |file| chat.add_message(role: :user, content: "Here", attachments: [file]) }

      described_in(chat, files[1]).should end_with("The earlier report.bin is now at attachments/report-2.bin.")
      described_in(chat, files[2]).should end_with("attachments/report.bin. " \
                                                   "The earlier report.bin is now at attachments/report-3.bin.")
    end

    it "says where a numbered file moved when a folder needs its name" do
      chat = CE.chat(FakeSandbox.new).with_code_execution
      chat.add_message(role: :user, content: "One", attachments: [S.binary("old")])
      chat.add_message(role: :user, content: "Two", attachments: [S.binary("new")])
      part = CE.attachment("part", "report-2.bin/part.bin")
      chat.add_message(role: :user, content: "Three", attachments: [part])

      described_in(chat, part).should end_with("The earlier report-2.bin is now at attachments/report-3.bin.")
    end

    it "has no handler without code execution or a callback" do
      CE.chat(FakeSandbox.new).code_execution_spec_handler.should be_nil
    end

    it "describes nothing without code execution" do
      chat = CE.chat(FakeSandbox.new)
      chat.convert_unsupported_attachments { nil }

      chat.code_execution_spec_handler.not_nil!.call(S.binary("old")).should be_nil
    end

    it "prefers a conversion, made once, over a description" do
      file = S.binary("old")
      converted = CE.attachment("text", "report.txt")
      calls = 0
      chat = CE.chat(FakeSandbox.new).with_code_execution
      chat.convert_unsupported_attachments do
        calls += 1
        converted
      end

      2.times { chat.code_execution_spec_handler.not_nil!.call(file).should be(converted) }
      calls.should eq(1)
    end

    it "shows the model the same transcript after a newer file of the same name arrives" do
      messages = S.returned("call_1", S.binary("old"))
      before = CrystalLLM::CodeExecution.for_model(messages)[1].attachments.first.content

      later = messages + [CrystalLLM::Message.new(role: :user, content: "Hi", attachments: [S.binary("new")])]
      after = CrystalLLM::CodeExecution.for_model(later)[1].attachments.first.content

      after.should eq(before)
    end

    it "keeps the first description of a file that is attached again" do
      first = S.binary("old")
      messages = S.returned("call_1", first)
      before = CrystalLLM::CodeExecution.for_model(messages)[1].attachments.first.content

      later = messages + S.returned("call_2", S.binary("new")) + S.returned("call_3", first)
      after = CrystalLLM::CodeExecution.for_model(later)[1].attachments.first.content

      after.should eq(before)
    end

    it "says where a file moved when it is attached again beside the newer one" do
      first = S.binary("old")
      newer = S.binary("new")

      seen = CrystalLLM::CodeExecution.for_model(S.returned("call_1", first) + S.returned("call_2", first, newer))

      seen[3].attachments.last.content.to_s.should end_with("The earlier report.bin is now at attachments/report-2.bin.")
    end

    it "reports no move between two files that arrive together" do
      seen = CrystalLLM::CodeExecution.for_model(S.returned("call_1", S.binary("old"), S.binary("new")))

      seen[1].attachments.map(&.content.to_s).all?(&.ends_with?(".bin.")).should be_true
    end

    it "says where an earlier file moved when the newer one is shown in full" do
      long = CE.attachment("a,b" * CrystalLLM::CodeExecution::MAX_MODEL_TEXT, "rows.csv")
      short = CE.attachment("a,b", "rows.csv")

      seen = CrystalLLM::CodeExecution.for_model(S.returned("call_1", long) + S.returned("call_2", short))

      seen[1].attachments.size.should eq(1)
      seen[1].attachments.first.content.to_s.should contain("read it at attachments/rows.csv.")
      seen[3].attachments.first.should be(short)
      seen[3].attachments.last.content.should eq("The earlier rows.csv is now at attachments/rows-2.csv.")
    end
  end

  describe "#with_code_execution" do
    it "enables code execution with Ruby and shell by default" do
      chat = CE.chat(FakeSandbox.new)

      chat.with_code_execution.should be(chat)
      chat.code_execution.as(CrystalLLM::CodeExecution::Options).to_h.should eq({"languages" => JSON.parse(%(["ruby", "shell"]))})
      chat.tools.keys.should contain("run_code")
    end

    it "accepts options as keywords or a Hash" do
      chat = CE.chat(FakeSandbox.new)
      chat.with_code_execution(languages: [:python], gems: %w[prawn])
      chat.code_execution.as(CrystalLLM::CodeExecution::Options).to_h
        .should eq({"languages" => JSON.parse(%(["python"])), "gems" => JSON.parse(%(["prawn"]))})

      chat.with_code_execution({"languages" => ["ruby"]})
      chat.code_execution.as(CrystalLLM::CodeExecution::Options).to_h.should eq({"languages" => JSON.parse(%(["ruby"]))})
    end

    it "adds Python when Python packages are declared" do
      chat = CE.chat(FakeSandbox.new)
      chat.with_code_execution(python: %w[pandas])

      chat.code_execution.as(CrystalLLM::CodeExecution::Options).languages.should eq(%w[ruby python shell])
      chat.with_code_execution(virtualenv: "/opt/venv").code_execution.as(CrystalLLM::CodeExecution::Options)
        .languages.should eq(%w[ruby python shell])
    end

    it "adds JavaScript when npm packages are declared" do
      chat = CE.chat(FakeSandbox.new)
      chat.with_code_execution(npm: %w[pptxgenjs])

      chat.code_execution.as(CrystalLLM::CodeExecution::Options).languages.should eq(%w[ruby javascript shell])
      CE.tool(chat).description.not_nil!.should contain("JavaScript has these npm packages: pptxgenjs.")
      chat.with_code_execution(node_modules: "/opt/app/node_modules", python: %w[pandas])
        .code_execution.as(CrystalLLM::CodeExecution::Options).languages.should eq(%w[ruby python javascript shell])
    end

    it "disables code execution with false" do
      chat = CE.chat(FakeSandbox.new)
      chat.with_code_execution.with_code_execution(false)

      chat.code_execution.should be_false
      chat.tools.has_key?("run_code").should be_false
    end

    it "rejects nil, unknown options, unknown languages, and options with false" do
      chat = CE.chat(FakeSandbox.new)

      expect_raises(ArgumentError, /accepts false or code execution/) { chat.with_code_execution(nil) }
      expect_raises(ArgumentError, /got memory/) { chat.with_code_execution(memory: 1) }
      expect_raises(ArgumentError, /got timeout/) { chat.with_code_execution(timeout: 5) }
      expect_raises(ArgumentError, /got cobol/) { chat.with_code_execution(languages: [:cobol]) }
      expect_raises(ArgumentError, /at least one language/) { chat.with_code_execution(languages: [] of String) }
      expect_raises(ArgumentError, /cannot be nil/) { chat.with_code_execution(gems: nil) }
      expect_raises(ArgumentError, /does not accept/) { chat.with_code_execution(false, gems: %w[a]) }
      expect_raises(ArgumentError, /not both/) { chat.with_code_execution(gems: %w[a], gem_home: "/g") }
      expect_raises(ArgumentError, /not both/) { chat.with_code_execution(python: %w[a], virtualenv: "/v") }
      expect_raises(ArgumentError, /not both/) { chat.with_code_execution(npm: %w[a], node_modules: "/n") }
    end

    it "raises ConfigurationError without a sandbox" do
      plain = CE.chat(nil)

      expect_raises(CrystalLLM::ConfigurationError, /config.sandbox/) { plain.with_code_execution }
    end

    it "runs in the sandbox of the chat's current context" do
      sandbox = FakeSandbox.new
      other = FakeSandbox.new
      chat = CE.chat(sandbox).with_code_execution
      chat.with_context(CrystalLLM.context { |config| config.sandbox = other })

      CE.run_code(chat)

      other.code_runs.size.should eq(1)
      sandbox.code_runs.should be_empty
    end

    it "raises ConfigurationError when the current context has no sandbox" do
      chat = CE.chat(FakeSandbox.new).with_code_execution
      chat.with_context(CrystalLLM.context { |config| config.sandbox = nil })

      expect_raises(CrystalLLM::ConfigurationError, /config.sandbox/) { CE.run_code(chat) }
    end

    it "refuses a tool of the same name" do
      chat = CE.chat(FakeSandbox.new).with_tools(S::OwnRunCode).with_code_execution

      expect_raises(ArgumentError, /Two tools are named run_code/) { chat.tools }
    end
  end

  describe "the run_code tool" do
    it "reports each line of its output as progress while the code runs" do
      sandbox = FakeSandbox.new(output: ["Downloading\n", "Converting page 1\n", "Converting page 2"])

      S.progress_of(sandbox).should eq(["Downloading", "Converting page 1", "Converting page 2"])
      sandbox.code_runs.last.streamed.should be_true
    end

    it "strips the lines it reports and skips blank ones" do
      S.progress_of(FakeSandbox.new(output: ["  Done  \n", "\n", "  \t\n"])).should eq(["Done"])
    end

    it "reports only the start of a long line" do
      S.progress_of(FakeSandbox.new(output: ["#{"a" * 500}\n"])).should eq(["a" * 200])
    end

    it "does not stream the output when nothing listens for progress" do
      sandbox = FakeSandbox.new(output: ["Downloading\n"])
      CE.run_code(CE.chat(sandbox).with_code_execution)

      sandbox.code_runs.last.streamed.should be_false
    end

    it "lists only the languages the sandbox can run" do
      tool = CE.tool(CE.chat(FakeSandbox.new(missing: ["python3"])).with_code_execution(languages: %i[ruby python shell]))

      tool.languages.should eq(%w[ruby shell])
      tool.parameters_schema.not_nil!["properties"]["language"]["enum"].should eq(JSON.parse(%(["ruby", "shell"])))
      tool.description.not_nil!.should start_with("Runs Ruby or shell code in a sandbox")
      tool.description.not_nil!.should_not contain("Python")
    end

    it "raises ConfigurationError when the sandbox runs none of the languages" do
      tool = CE.tool(CE.chat(FakeSandbox.new(missing: ["python3"])).with_code_execution(languages: [:python]))

      expect_raises(CrystalLLM::ConfigurationError, /cannot run python/) { tool.languages }
    end

    it "says why the sandbox cannot run a language, in the error and the debug log" do
      tool = CE.tool(CE.chat(FakeSandbox.new(missing: ["ruby"])).with_code_execution(languages: [:ruby]))

      logged = capture_log do
        expect_raises(CrystalLLM::ConfigurationError, "The sandbox cannot run ruby: ruby: not found") { tool.languages }
      end
      logged.should contain("Code execution cannot run Ruby: ruby: not found")
    end

    it "says how a language check ended when it printed nothing" do
      sandbox = S::Unchecking.new(handler: CE.handler { FakeSandbox.result(exit_code: -1) })
      tool = CE.tool(CE.chat(sandbox).with_code_execution(languages: %i[ruby shell]))

      expect_raises(CrystalLLM::ConfigurationError,
        "The sandbox cannot run ruby: the check exited with -1; shell: the check exited with -1") { tool.languages }
    end

    it "says when a language check ran out of time" do
      sandbox = S::Unchecking.new(handler: CE.handler { FakeSandbox.result(timed_out: true, exit_code: 0) })
      tool = CE.tool(CE.chat(sandbox).with_code_execution(languages: [:ruby]))

      expect_raises(CrystalLLM::ConfigurationError, "The sandbox cannot run ruby: the check timed out") { tool.languages }
    end

    it "lets the code and the language checks load the libraries Ruby's extensions link" do
      S.ruby!
      sandbox = FakeSandbox.new
      CE.run_code(CE.chat(sandbox).with_code_execution)
      libraries = CrystalLLM::CodeExecution::RubyInstallation.current.libraries

      sandbox.runs.map(&.libraries).uniq.should eq([libraries])
      libraries.should contain(CrystalLLM::CodeExecution::RubyInstallation::Info.current.ruby)
    end

    it "checks what a sandbox can run once, however many chats use it" do
      sandbox = FakeSandbox.new
      context = CE.context(sandbox)
      chats = Array.new(2) { context.chat(model: "scripted-1").with_code_execution }

      chats.each { |chat| CE.tool(chat).languages }

      sandbox.runs.size.should eq(2)
    end

    it "checks a sandbox Proc once, when it builds a new sandbox each call" do
      built = [] of FakeSandbox
      chat = CE.chat(FakeSandbox.new)
      tool = CE.tool(chat.with_code_execution(sandbox: -> { FakeSandbox.new.tap { |one| built << one } }))

      3.times { tool.languages }

      built.sum(&.runs.size).should eq(2)
      tool.@languages.size.should eq(1)
    end

    it "checks a sandbox a Proc names as its class, shared by every chat" do
      S::CountingSandbox.checks = 0
      chat = CE.chat(FakeSandbox.new)

      2.times { CE.tool(chat.with_code_execution(sandbox: -> { "ChatCodeExecutionSpec::CountingSandbox" })).languages }

      S::CountingSandbox.checks.should eq(2)
    end

    it "checks the sandbox it keys the answer under, when a Proc changes its answer" do
      answers = [S::AbleSandbox, S::UnableSandbox]
      chat = CE.chat(FakeSandbox.new)
      tool = CE.tool(chat.with_code_execution(sandbox: -> { answers.shift? }))
      answers.replace([S::AbleSandbox, S::UnableSandbox])

      tool.languages.should eq(%w[ruby shell])
    end

    it "checks each sandbox class a Proc returns" do
      current = FakeSandbox.as(FakeSandbox.class)
      chat = CE.chat(FakeSandbox.new)
      tool = CE.tool(chat.with_code_execution(sandbox: -> { current }))

      tool.languages
      current = S::OtherSandbox

      tool.languages.should eq(%w[ruby shell])
      tool.@languages.size.should eq(2)
    end

    it "lets go of a sandbox once nothing else uses it" do
      chat = CE.chat(FakeSandbox.new)
      references = [] of WeakRef(FakeSandbox)
      done = Channel(Nil).new
      spawn do
        10.times do
          sandbox = S::LetGoSandbox.new
          references << WeakRef.new(sandbox.as(FakeSandbox))
          CE.tool(chat.with_code_execution(sandbox: sandbox)).languages
        end
        chat.with_code_execution(false)
        done.send(nil)
      end
      done.receive
      GC.collect

      references.count(&.value).should be < 10
    end

    it "describes the sandbox's timeout and network, and the declared packages" do
      chat = CE.chat(FakeSandbox.new)
      online = FakeSandbox.new(timeout: 30.0, network: {allow: ["pypi.org"]})
      tool = CE.tool(chat.with_code_execution(sandbox: online, gems: %w[prawn], python: %w[pandas]))
      version = CrystalLLM::CodeExecution::RubyInstallation.current.version

      tool.description.not_nil!.should contain("Stops after 30 seconds.")
      tool.description.not_nil!.should contain("Can reach only pypi.org.")
      tool.description.not_nil!.should contain("Ruby #{version} has these gems: prawn.")
      tool.description.not_nil!.should contain("Python has these packages: pandas.")
      CE.tool(chat.with_code_execution(sandbox: FakeSandbox.new(network: true))).description.not_nil!
        .should contain("Can reach the network.")
      CE.tool(chat.with_code_execution).description.not_nil!.should contain("No network access.")
    end

    it "runs the code in a fresh run directory with only the Ruby installation readable" do
      S.ruby!
      sandbox = FakeSandbox.new(timeout: 12.0)
      result = CE.run_code(CE.chat(sandbox).with_code_execution, "puts 1 + 1")
      run = sandbox.code_runs.last
      directory = run.directory.not_nil!
      scratch = File.dirname(directory)
      info = CrystalLLM::CodeExecution::RubyInstallation::Info.current

      CE.report(result).should eq(JSON.parse(%({"exit_code": 0, "stdout": "", "stderr": ""})))
      run.command.should eq(["ruby", File.join(scratch, "source", "main.rb")])
      run.readable.should contain(info.prefix)
      run.readable.should_not contain(Dir.current)
      run.denied.should eq(CrystalLLM::CodeExecution::RubyInstallation.current.denied)
      run.writable.should eq([directory, File.join(scratch, "home"), File.join(scratch, "tmp")])
      run.network.should be_nil
      run.timeout.should eq(12)
      run.env["HOME"].should eq(File.join(scratch, "home"))
      run.env["TMPDIR"].should eq(File.join(scratch, "tmp"))
      run.env["XDG_CACHE_HOME"].should eq(File.join(scratch, "home", ".cache"))
      run.env.keys.sort.should eq(%w[HOME LANG PATH RUN_DIR TMPDIR XDG_CACHE_HOME])
      run.env["RUN_DIR"].should eq(directory)
      run.env["PATH"].should start_with(info.bindir.not_nil!)
      File.exists?(directory).should be_false
    end

    it "writes the source to a file for each language" do
      sources = [] of String
      sandbox = FakeSandbox.new(handler: CE.handler do |run|
        sources << File.read(run.command.last) if run.command.last.includes?("main.")
        FakeSandbox.result
      end)
      chat = CE.chat(sandbox).with_code_execution(languages: %i[ruby python shell])

      CE.run_code(chat, "print(1)", "python")
      CE.run_code(chat, "echo 1", "shell")

      sandbox.code_runs.map(&.command.first).should eq(%w[python3 sh])
      sandbox.code_runs.map { |run| File.basename(run.command.last) }.should eq(%w[main.py main.sh])
      sources.should eq(["print(1)", "echo 1"])
    end

    it "stops runs after two minutes when the sandbox sets no timeout" do
      sandbox = FakeSandbox.new
      CE.run_code(CE.chat(sandbox).with_code_execution)

      sandbox.code_runs.last.timeout.should eq(120)
    end

    it "reports a run whose sandbox result names no blocked hosts" do
      sandbox = FakeSandbox.new(handler: CE.handler { S::PlainResult.new })
      tool = CE.tool(CE.chat(sandbox).with_code_execution)

      CE.report(tool.call(language: "shell", code: "echo hi"))
        .should eq(JSON.parse(%({"exit_code": 0, "stdout": "hi", "stderr": ""})))
    end

    it "emits code_execution.crystal_llm for each run" do
      recorder = CE::Recorder.new
      sandbox = FakeSandbox.new(handler: CE.handler do |run|
        File.write(File.join(run.directory.not_nil!, "out.txt"), "x")
        FakeSandbox.result(exit_code: 3, blocked: ["evil.example:443"])
      end)
      chat = CE.chat(sandbox, instrumenter: recorder).with_code_execution
      CE.run_code(chat, "exit 3", "shell")

      payload = recorder.payloads.first
      payload["chat"].as(CrystalLLM::Chat).should be(chat)
      payload["tool_name"].should eq("run_code")
      payload["language"].should eq("shell")
      payload["sandbox"].should be_nil
      payload["timeout"].should eq(120)
      payload["network"].should eq(false)
      payload["exit_code"].should eq(3)
      payload["timed_out"].should eq(false)
      payload["blocked_hosts"].should eq(["evil.example:443"])
      payload["files"].should eq(["out.txt"])
      payload["duration"].should be_a(Float64)
    end

    it "names the tool call a run answers in code_execution.crystal_llm" do
      recorder = CE::Recorder.new
      chat = CE.chat(FakeSandbox.new, instrumenter: recorder).with_code_execution
      tool_call = CrystalLLM::ToolCall.new(id: "call_42", name: "run_code", arguments: {} of String => JSON::Any)

      CE.tool(chat).call(language: "shell", code: "true", tool_call: tool_call)

      recorder.payloads.size.should eq(1)
      recorder.payloads.first["tool_call_id"].should eq("call_42")
    end

    it "links mounted directories at fixed paths in the working directory" do
      CE.with_directory do |skill|
        seen = nil
        sandbox = FakeSandbox.new(handler: CE.handler do |run|
          link = File.join(run.directory.not_nil!, "skills", "reports")
          seen = {File.symlink?(link), File.readlink(link), run.readable.includes?(skill)}
          FakeSandbox.result
        end)
        tool = CrystalLLM::CodeExecution.new(sandbox: sandbox, skills: -> { {"skills/reports" => skill} })

        result = tool.call(language: "ruby", code: "x")

        seen.should eq({true, skill, true})
        CE.files(result).should be_empty
      end
    end

    it "mounts directories read-only at the paths it is given" do
      CE.with_directory do |templates|
        seen = nil
        sandbox = FakeSandbox.new(handler: CE.handler do |run|
          link = File.join(run.directory.not_nil!, "templates", "office")
          seen = {File.readlink(link), run.readable.includes?(templates), run.writable.includes?(templates)}
          FakeSandbox.result
        end)
        chat = CE.chat(sandbox).with_code_execution(mounts: {"templates/office" => Path.new(templates)})

        result = CE.run_code(chat, "x")

        seen.should eq({templates, true, false})
        CE.files(result).should be_empty
        CE.tool(chat).description.not_nil!.should contain("These folders are available read-only: ./templates/office.")
      end
    end

    it "resolves a mounts Proc before each run" do
      CE.with_directory do |first|
        CE.with_directory do |second|
          current = first
          links = [] of String
          sandbox = FakeSandbox.new(handler: CE.handler do |run|
            links << File.readlink(File.join(run.directory.not_nil!, "templates"))
            FakeSandbox.result
          end)
          chat = CE.chat(sandbox).with_code_execution(mounts: -> { {"templates" => current} })

          CE.run_code(chat, "x")
          current = second
          CE.run_code(chat, "x")

          links.should eq([first, second])
        end
      end
    end

    it "leaves mounts out of the description when there are none" do
      chat = CE.chat(FakeSandbox.new).with_code_execution(mounts: -> { {} of String => String })

      CE.tool(chat).description.not_nil!.should_not contain("read-only:")
    end

    it "refuses mounts that are not directories or that take a reserved path" do
      chat = CE.chat(FakeSandbox.new)

      expect_raises(ArgumentError, /Hash or a Proc/) { chat.with_code_execution(mounts: ["templates"]) }
      expect_raises(ArgumentError, /not a path/) { chat.with_code_execution(mounts: {"/abs" => Dir.current}) }
      expect_raises(ArgumentError, /not a path/) { chat.with_code_execution(mounts: {"a/../b" => Dir.current}) }
      expect_raises(ArgumentError, /not a path/) { chat.with_code_execution(mounts: {"attachments" => Dir.current}) }
      expect_raises(ArgumentError, /reserved/) { chat.with_code_execution(mounts: {"skills/x" => Dir.current}) }

      chat.with_code_execution(mounts: -> { {"templates" => File.join(Dir.current, "missing")} })
      expect_raises(ArgumentError, /is not a directory/) { CE.run_code(chat) }
    end

    it "refuses mounts outside the working directory" do
      tool = CrystalLLM::CodeExecution.new(sandbox: FakeSandbox.new, mounts: -> { {"../escape" => Dir.current} })

      expect_raises(ArgumentError, /not a path inside/) { tool.call(language: "ruby", code: "x") }
    end

    it "refuses mounts that share a path or sit inside one another, before linking any" do
      CE.with_directory do |outer|
        CE.with_directory do |inner|
          chat = CE.chat(FakeSandbox.new)
          [{"docs" => outer, "docs/api" => inner}, {"docs/api" => inner, "docs" => outer},
           {"docs" => outer, "docs/" => inner}].each do |mounts|
            expect_raises(ArgumentError, /overlap/) { chat.with_code_execution(mounts: mounts) }
          end

          chat.with_code_execution(mounts: -> { {"docs" => outer, "docs/api" => inner} })
          expect_raises(ArgumentError, %r{"docs" and "docs/api" overlap}) { CE.run_code(chat) }
          Dir.children(outer).should be_empty
        end
      end
    end

    it "mounts sibling paths that only share a folder or a prefix" do
      CE.with_directory do |first|
        CE.with_directory do |second|
          names = ["docs", "docs_v2", "docs\n2026", "shared/a", "shared/b"]
          directories = [first, second, first, first, second]
          links = [] of String
          sandbox = FakeSandbox.new(handler: CE.handler do |run|
            links = names.map { |path| File.readlink(File.join(run.directory.not_nil!, path)) }
            FakeSandbox.result
          end)
          mounts = names.zip(directories).to_h
          CE.chat(FakeSandbox.new).with_code_execution(mounts: mounts)

          CrystalLLM::CodeExecution.new(sandbox: sandbox, mounts: -> { mounts }).call(language: "ruby", code: "x")

          links.should eq(directories)
        end
      end
    end

    it "runs JavaScript with node and finds the npm packages next to the script" do
      CE.with_directory do |project|
        node_modules = File.join(project, "node_modules")
        Dir.mkdir(node_modules)
        seen = nil
        sandbox = FakeSandbox.new(handler: CE.handler do |run|
          script = run.command.last
          seen = {run.command.first, File.basename(script),
                  File.readlink(File.join(File.dirname(script), "node_modules")), run.readable.includes?(node_modules)}
          FakeSandbox.result
        end)
        tool = CE.tool(CE.chat(sandbox).with_code_execution(node_modules: node_modules))

        tool.call(language: "javascript", code: "console.log(1)")

        seen.should eq({"node", "main.js", node_modules, true})
        tool.parameters_schema.not_nil!["properties"]["language"]["enum"]
          .should eq(JSON.parse(%(["ruby", "javascript", "shell"])))
      end
    end

    it "takes only the program when one language is allowed, and runs it in that language" do
      sandbox = FakeSandbox.new
      tool = CE.tool(CE.chat(sandbox).with_code_execution(languages: ["shell"]))

      tool.call(code: "echo hi")

      schema = tool.parameters_schema.not_nil!
      schema["properties"].as_h.keys.should eq(%w[code])
      schema["required"].should eq(JSON.parse(%(["code"])))
      File.basename(sandbox.code_runs.last.command.last).should eq("main.sh")
    end

    it "asks for the language when several are allowed and the call names none" do
      tool = CE.tool(CE.chat(FakeSandbox.new).with_code_execution(languages: %w[ruby shell]))

      CE.error(tool.call(code: "puts 1")).should eq("Say which language the code is in: ruby, shell")
      tool.parameters_schema.not_nil!["required"].as_a.map(&.as_s).should eq(%w[language code])
    end

    it "refuses a language it was not given" do
      chat = CE.chat(FakeSandbox.new).with_code_execution(languages: [:ruby])

      CE.error(CE.run_code(chat, "echo hi", "shell")).should eq("Unsupported language shell. Use one of: ruby")
    end

    it "returns the files the code writes as attachments" do
      png = File.read(CE::FIXTURE_PNG)
      chat = CE.chat(CE.writing({"chart.png" => png, "data/out.csv" => "a,b\n1,2\n"})).with_code_execution
      result = CE.run_code(chat, "plot")
      files = CE.files(result)

      CE.report(result)["files"].should eq(JSON.parse(%(["chart.png", "data/out.csv"])))
      files.map(&.filename).should eq(%w[chart.png data/out.csv])
      files.first.mime_type.should eq("image/png")
      files.first.content.should eq(png)
      files.last.content.should eq("a,b\n1,2\n")
    end

    it "returns only the report when the code writes no files" do
      CE.run_code(CE.chat(FakeSandbox.new).with_code_execution).should be_a(String)
    end

    it "keeps returned files in temporary files, not in memory, once the run ends" do
      chat = CE.chat(CE.writing({"a.bin" => "first", "b.bin" => "second"})).with_code_execution
      files = CE.files(CE.run_code(chat, "write"))

      files.map(&.source).all?(File).should be_true
      files.map { |file| File.basename(file.source.as(File).path) }.all?(&.starts_with?("crystal_llm-output-")).should be_true
      files.map(&.mime_type).uniq.should eq(["application/octet-stream"])
      files.map(&.@content).all?(Nil).should be_true
      files.map(&.content).should eq(%w[first second])
    end

    it "leaves out symlinks, hidden files, and caches" do
      sandbox = FakeSandbox.new(handler: CE.handler do |run|
        directory = run.directory.not_nil!
        File.symlink("/etc/hostname", File.join(directory, "leak.txt"))
        Dir.mkdir(File.join(directory, "__pycache__"))
        File.write(File.join(directory, "__pycache__", "x.pyc"), "x")
        File.write(File.join(directory, ".secret"), "x")
        File.write(File.join(directory, "kept.txt"), "kept")
        FakeSandbox.result
      end)

      CE.files(CE.run_code(CE.chat(sandbox).with_code_execution, "x")).map(&.filename).should eq(["kept.txt"])
    end

    it "skips what it cannot read and still removes the run directory" do
      pending!("root reads and removes files whatever their permissions") if LibC.getuid.zero?

      directory = nil
      sandbox = FakeSandbox.new(handler: CE.handler do |run|
        root = run.directory.not_nil!
        directory = root
        %w[locked sealed].each { |name| Dir.mkdir(File.join(root, name)) }
        %w[locked/kept.txt sealed/lost.txt secret.txt].each { |name| File.write(File.join(root, name), "x") }
        {"secret.txt" => 0o000, "locked" => 0o555, "sealed" => 0o000}.each do |name, mode|
          File.chmod(File.join(root, name), mode)
        end
        FakeSandbox.result
      end)
      result = CE.run_code(CE.chat(sandbox).with_code_execution, "x")

      CE.files(result).map(&.filename).should eq(["locked/kept.txt"])
      CE.report(result)["skipped_files"].should eq(JSON.parse(%(["sealed (unreadable)", "secret.txt (unreadable)"])))
      File.exists?(File.dirname(directory.not_nil!)).should be_false
    end

    it "caps the number and size of returned files" do
      S.restoring_limits do
        CrystalLLM::CodeExecution.max_files = 2
        files = {"a.txt" => "a", "b.txt" => "b", "big.txt" => "x" * 11, "c.txt" => "c"}
        ChatSpec.script
        chat = CrystalLLM.context do |config|
          config.sandbox = CE.writing(files)
          config.code_execution_max_file_size = 10
        end.chat(model: "scripted-1").with_code_execution
        result = CE.run_code(chat, "x")

        CE.files(result).map(&.filename).should eq(%w[a.txt b.txt])
        CE.report(result)["skipped_files"]
          .should eq(JSON.parse(%(["big.txt (larger than 10 bytes)", "c.txt (more than 2 files)"])))
      end
    end

    it "names 50 of the files it leaves out and counts the rest" do
      files = (10...82).to_h { |number| {"#{number}.txt", "x"} }

      skipped = CE.report(CE.run_code(CE.chat(CE.writing(files)).with_code_execution))["skipped_files"].as_a

      {skipped.size, skipped.first, skipped.last}.should eq({51, "20.txt (more than 10 files)", "12 more files"})
    end

    it "copies the conversation files in read-only" do
      seen = {} of String => String
      sandbox = FakeSandbox.new(handler: CE.handler do |run|
        inputs = File.join(run.directory.not_nil!, "attachments")
        Dir.children(inputs).sort.each { |name| seen[name] = File.read(File.join(inputs, name)) }
        run.readable.should contain(File.readlink(inputs))
        FakeSandbox.result
      end)
      chat = CE.chat(sandbox).with_code_execution
      chat.add_message(role: :user, content: "Look", attachments: [CE::FIXTURE_PNG])
      chat.add_message(role: :user, content: "Data", attachments: [CE.attachment("1,2", "../../data.csv")])

      CE.run_code(chat, "x")

      seen.keys.should eq(%w[data.csv ruby.png])
      seen["data.csv"].should eq("1,2")
    end

    it "copies in a page attached by its root URL" do
      page = ->(context : HTTP::Server::Context, _count : Int32) do
        context.response.content_type = "text/html"
        context.response.print("<html>")
        nil
      end
      TransportSpec.with_server(page) do |base, _requests|
        seen = nil
        sandbox = FakeSandbox.new(handler: CE.handler do |run|
          seen = File.read(File.join(run.directory.not_nil!, "attachments", "file"))
          FakeSandbox.result
        end)
        chat = CE.chat(sandbox).with_code_execution
        chat.add_message(role: :user, content: "Read it", attachments: [CrystalLLM::Attachment.new("#{base}/")])

        CE.run_code(chat)

        seen.should eq("<html>")
      end
    end

    it "copies returned files in at the paths they were written to" do
      seen = {} of String => String
      sandbox = FakeSandbox.new(handler: CE.handler do |run|
        inputs = File.join(run.directory.not_nil!, "attachments")
        CE.files_in(File.realpath(inputs)).each { |name| seen[name] = File.read(File.join(inputs, name)) }
        FakeSandbox.result
      end)
      chat = CE.chat(sandbox).with_code_execution
      returned = {"out/a.txt" => "first", "other/a.txt" => "second", "report.zip" => "PK"}.map do |name, content|
        CE.attachment(content, name)
      end
      chat.add_message(role: :tool, content: "{}", attachments: returned, tool_call_id: "call_1")

      CE.run_code(chat, "x")

      seen.should eq({"other/a.txt" => "second", "out/a.txt" => "first", "report.zip" => "PK"})
      CrystalLLM::CodeExecution.describe(returned.first).content.to_s.should contain("read it at attachments/out/a.txt.")
    end

    it "lets a later returned file replace a file or directory in its way" do
      seen = [] of String
      sandbox = FakeSandbox.new(handler: CE.handler do |run|
        seen = CE.files_in(File.realpath(File.join(run.directory.not_nil!, "attachments")))
        FakeSandbox.result
      end)
      chat = CE.chat(sandbox).with_code_execution
      %w[out out/a.txt data/b.txt data].each_with_index do |name, index|
        chat.add_message(role: :tool, content: "{}", tool_call_id: "call_#{index}",
          attachments: [CE.attachment("x", name)])
      end

      CE.run_code(chat, "x")

      seen.should eq(%w[data out/a.txt])
    end

    it "reports a timeout" do
      sandbox = FakeSandbox.new(handler: CE.handler { FakeSandbox.result(exit_code: nil, timed_out: true, stdout: "partial") })
      result = CE.run_code(CE.chat(sandbox).with_code_execution, "sleep")

      CE.report(result).should eq(JSON.parse(
        %({"stdout": "partial", "stderr": "", "error": "The code ran past its time limit and was stopped"})))
    end

    it "reports a limit the code used up, and the CPU time it used" do
      recorder = CE::Recorder.new
      sandbox = FakeSandbox.new(handler: CE.handler do
        FakeSandbox.result(exit_code: nil, cpu_time: 2.01, limit_exceeded: "cpu_time")
      end)
      result = CE.run_code(CE.chat(sandbox, instrumenter: recorder).with_code_execution, "loop {}")

      CE.report(result)["error"].should eq("The code used up its CPU time and was stopped")
      recorder.payloads.size.should eq(1)
      recorder.payloads.first["cpu_time"].should eq(2.01)
      recorder.payloads.first["limit_exceeded"].should eq("cpu_time")
    end

    it "describes the sandbox's resource limits" do
      limits = {"cpu_time" => 120_i64, "memory" => 2_i64 * (1024_i64 ** 3)} of String => CrystalLLM::MXC::Sandbox::Limit
      chat = CE.chat(FakeSandbox.new)
      tool = CE.tool(chat.with_code_execution(sandbox: FakeSandbox.new(limits: limits)))

      tool.description.not_nil!.should contain("Each process may use 120 seconds of CPU time and 2048 MB of memory.")
    end

    it "describes a limit of one second and of processes" do
      limited = FakeSandbox.new(limits: {"cpu_time" => 1_i64, "processes" => 4_i64} of String => CrystalLLM::MXC::Sandbox::Limit)
      tool = CE.tool(CE.chat(FakeSandbox.new).with_code_execution(sandbox: limited))

      tool.description.not_nil!.should contain("Each process may use 1 second of CPU time and 4 processes at once.")
    end

    it "runs code without a chat calling it" do
      tool = CE.tool(CE.chat(FakeSandbox.new).with_code_execution)

      CE.report(tool.execute(code: "1", language: "ruby"))["exit_code"].should eq(0)
    end

    it "reports blocked hosts" do
      sandbox = FakeSandbox.new(handler: CE.handler { FakeSandbox.result(exit_code: 1, blocked: ["evil.example:443"]) })
      result = CE.run_code(CE.chat(sandbox).with_code_execution, "x")

      CE.report(result)["blocked_hosts"].should eq(JSON.parse(%(["evil.example:443"])))
    end

    it "keeps the start and end of long output" do
      S.restoring_limits do
        CrystalLLM::CodeExecution.max_output = 10
        sandbox = FakeSandbox.new(handler: CE.handler do
          FakeSandbox.result(stdout: "abcde#{"x" * 100}vwxyz", stderr: "\xFF")
        end)
        output = CE.report(CE.run_code(CE.chat(sandbox).with_code_execution, "x"))

        output["stdout"].should eq("abcde\n[100 characters omitted]\nvwxyz")
        output["stderr"].should eq("�")
      end
    end
  end

  describe "output as the code printed it" do
    it "keeps &, < and > in the output as the code printed them" do
      sandbox = FakeSandbox.new(handler: CE.handler { FakeSandbox.result(stdout: "<b>Tom & Jerry</b>") })

      CE.text(CE.run_code(CE.chat(sandbox).with_code_execution)).should contain(%("stdout":"<b>Tom & Jerry</b>"))
    end
  end

  describe "running code locally" do
    {"openai" => "gpt-5.6-luna", "anthropic" => "claude-haiku-4-5"}.each do |provider, model|
      it "#{provider}/#{model} runs code and returns the file it writes" do
        SandboxBackend.require!
        S.ruby!
        name = "chat_running_code_locally_#{provider}_#{model.gsub('.', '_')}_runs_code_and_returns_the_file_it_writes"
        RecordedChat.with_provider(provider, name) do |_requests|
          chat = CrystalLLM.context { |config| config.sandbox = CrystalLLM::MXC::Sandbox }
            .chat(model: model, provider: provider).with_code_execution(languages: ["ruby"])
          response = chat.ask("Use run_code once to compute the sum of the squares of 1 to 100, and write " \
                              "squares.csv with the columns n and square for n from 1 to 10. Then tell me the sum.")
          result = chat.messages.find!(&.tool_result?)

          response.content.to_s.should match(/338,?350/)
          result.attachments.map(&.filename).should contain("squares.csv")
          result.attachments.find! { |file| file.filename == "squares.csv" }.content.to_s.should contain("10,100")
        end
      end
    end
  end

  describe "the conversation loop" do
    it "attaches the files to the tool result and shows the model only what it can read" do
      png = File.read(CE::FIXTURE_PNG)
      chat = CE.chat(CE.writing({"chart.png" => png, "report.zip" => "PK"})).with_code_execution
      calls = ChatSpec.script(S.call_message(S.tool_call("plot")), ChatSpec.answer("Here is your chart."))

      chat.ask("Plot it")
      result = chat.messages.find!(&.tool_result?)
      sent = calls.last.messages.find!(&.tool_result?)

      result.attachments.map(&.filename).should eq(%w[chart.png report.zip])
      sent.attachments.map(&.filename).should eq(%w[chart.png report.zip.txt])
      sent.attachments.last.content.to_s.should contain("report.zip (application/zip, 2 bytes) is not shown here")
      sent.attachments.last.content.to_s.should contain("attachments/report.zip")
    end

    it "describes large text files instead of sending them to the model" do
      S.restoring_limits do
        CrystalLLM::CodeExecution.max_model_text = 4
        chat = CE.chat(CE.writing({"rows.csv" => "a,b\n1,2\n"})).with_code_execution
        call = S.tool_call("x")
        chat.add_message(role: :user, content: "Go")
        chat.add_message(S.call_message(call))
        result = CE.run_code(chat, "x")
        chat.add_message(role: :tool, content: CE.text(result), attachments: CE.files(result), tool_call_id: call.id)

        sent = chat.code_execution_spec_view.last.attachments
        sent.map(&.content.to_s).join.should contain("rows.csv (text/csv, 8 bytes) is not shown here")
        sent.map(&.content.to_s).join.should_not contain("1,2")
      end
    end

    it "describes uploads the provider cannot read so code can open them" do
      chat = S.zipless_chat(FakeSandbox.new).with_code_execution
      chat.add_message(role: :user, content: "Unzip this", attachments: [CE.attachment("PK", "archive.zip")])

      chat.render.to_json.should contain("archive.zip (application/zip, 2 bytes) is not shown here")
    end

    it "keeps the unsupported attachment error without code execution" do
      chat = S.zipless_chat(FakeSandbox.new)
      chat.add_message(role: :user, content: "Unzip this", attachments: [CE.attachment("PK", "archive.zip")])

      expect_raises(CrystalLLM::UnsupportedAttachmentError) { chat.render }
    end
  end
end
