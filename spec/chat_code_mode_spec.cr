# ported from spec/ruby_llm/chat_code_mode_spec.rb @ ruby_llm 2.3.0
# ruby_llm builds each example's tool from a block; here `Fn` and its
# subclasses take the block, and the declarations a block would add
# (`requires_approval`, `exclusive`) are the subclasses. Chats run on the
# scripted provider's models, except where an example renders a provider's
# request. The limits ruby_llm stubs as constants are class properties of
# `CodeExecution::Program`. Threads concurrency does not exist in Crystal,
# so the examples that run on both modes run on fibers.
# - "answers a request the code takes back before it is read" drives a Bridge
#   whose `written_at` deletes the request first, where ruby_llm stubs
#   File.lstat.
# - "raises when the requests cannot be read" has the program remove the
#   directory of the requests, where ruby_llm stubs Dir.each_child.
# Not ported: "raises when a tool exits its thread", since a tool cannot
# end the fiber it runs in.

require "./spec_helper"
require "./support/code_execution_helpers"
require "./support/recorded_chat"
require "./support/unsandboxed_runner"

module ChatCodeModeSpec
  # The calls that ran, each the tool's name and argument.
  class_property ran = [] of Array(String)
  # What the block of `Decided` returns.
  class_property decide : Proc(CrystalLLM::ToolCall, Bool?) = Proc(CrystalLLM::ToolCall, Bool?).new { nil }

  def self.runs : Array(Array(String))
    ran.dup.tap { ran.clear }
  end

  abstract class Named < CrystalLLM::Tool
    macro named(name)
      def self.tool_name : String
        {{ name }}
      end

      description "The #{{{ name }}.capitalize} tool"
    end

    def ran(argument : String) : Nil
      ChatCodeModeSpec.ran << [name, argument]
    end
  end

  class Stock < Named
    named "stock"

    def execute(sku : String)
      ran(sku)
      {sku: sku, units: sku.size}
    end
  end

  class Refund < Named
    named "refund"
    requires_approval

    def execute(order : String)
      ran(order)
      "refunded #{order}"
    end
  end

  class CRMRefund < Refund
    namespace "crm"
  end

  class Pick < Named
    named "pick"

    def execute(what : String)
      "picked #{ask("Which #{what}?")}".tap { ran(what) }
    end
  end

  # A tool named *name* that answers `given` with its block.
  class Fn < Named
    description "A tool"

    @body : Proc(String, Fn, CrystalLLM::ToolResult)

    def initialize(@fn_name : String, &body : String, Fn -> _)
      @body = Proc(String, Fn, CrystalLLM::ToolResult).new do |given, tool|
        CrystalLLM::Tool.result(body.call(given, tool)).as(CrystalLLM::ToolResult)
      end
    end

    def name : String
      @fn_name
    end

    def execute(given : JSON::Any)
      text = given.as_s? || given.to_json
      @body.call(text, self).tap { ran(text) }
    end
  end

  class Exclusive < Fn
    exclusive
  end

  class ExclusiveGated < Fn
    exclusive
    requires_approval
  end

  class Decided < Fn
    requires_approval { |call| ChatCodeModeSpec.decide.call(call) }
  end

  # A tool that is never stopped by its own timeout.
  class Stuck < Named
    named "stuck"
    {% if CrystalLLM::Tool.class.has_method?(:timeout) %}
      timeout false
    {% end %}

    def execute(given : String)
      CrystalLLM::Support::Cancellation.pause(30.0)
      "done"
    end
  end

  class CountedTask < CrystalLLM::Task
    def cancel : self
      ChatCodeModeSpec.ran << ["cancelled"]
      self
    end
  end

  # A tool whose call waits for a task until `finished` answers.
  class Slow < Named
    named "slow"

    @finished : Proc(CrystalLLM::Task, CrystalLLM::ToolResult | CrystalLLM::Task)

    def initialize(@interval : Float64, @counted : Bool = false,
                   @finished = Proc(CrystalLLM::Task, CrystalLLM::ToolResult | CrystalLLM::Task).new { JSON::Any.new("finished") })
    end

    def execute
      CrystalLLM::Task.new(poll_interval: @interval)
    end

    def task(state : Hash(String, JSON::Any), *, tool_call : CrystalLLM::ToolCall? = nil) : CrystalLLM::Task
      @counted ? CountedTask.new(poll_interval: @interval, tool_call: tool_call) : super
    end

    def resume(task : CrystalLLM::Task, arguments : Hash(String, JSON::Any))
      @finished.call(task)
    end
  end

  # Deletes the request it is asked about before it looks at it.
  class HastyBridge < CrystalLLM::CodeExecution::Bridge
    private def written_at(name : String) : Time
      File.delete?(File.join(requests, name)) if name.starts_with?('a')
      super
    end
  end

  # A chat and the runner its code runs on.
  class Setup
    getter runner = UnsandboxedRunner.new
    getter instrumenter = CaptureInstrumenter.new
    getter chat : CrystalLLM::Chat

    def initialize
      @chat = CodeExecutionSpec.chat(@runner, instrumenter: @instrumenter)
      ChatCodeModeSpec.ran.clear
    end

    # A chat on *provider*, for its wire format.
    def self.on(provider : String, model : String) : CrystalLLM::Chat
      RecordedChat.configure(provider, "http://127.0.0.1:9")
      CrystalLLM.context { |config| config.sandbox = UnsandboxedRunner.new }.chat(model: model, provider: provider)
    end

    # Adds a `run_code` call with *code*, which may call *tools*, and runs it.
    def start(code : String, *tools : CrystalLLM::Tool, language : String = "ruby") : Nil
      given = tools.to_a.map(&.as(CrystalLLM::Tool))
      chat.with_tools(given).with_code_execution(tools: given, languages: [language])
      chat.add_message(role: :user, content: "Go")
      call = CrystalLLM::ToolCall.new(id: "call_1", name: "run_code", arguments: {"code" => JSON::Any.new(code)})
      chat.add_message(CrystalLLM::Message.new(role: :assistant, content: "", tool_calls: [call]))
      chat.run_tools
    end

    def report : JSON::Any
      JSON.parse(chat.messages.last.content.to_s)
    end

    def stdout : String
      report["stdout"].as_s
    end

    def question : CrystalLLM::Question
      chat.pending_questions.first
    end

    def questions : Array(String)
      chat.pending_questions.map(&.id)
    end
  end

  def self.with_marker(&)
    CodeExecutionSpec.with_directory { |directory| yield File.join(directory, "ran") }
  end

  def self.ruby! : Nil
    pending!("ruby is not on the PATH") unless CrystalLLM::CodeExecution::RubyInstallation::Info.current.prefix
  end
end

# ruby_llm's examples reach these with `instance_variable_get` and `send`.
class CrystalLLM::Chat
  # Marks the last call of the program of *call* as one that started.
  def code_mode_spec_interrupt(call : ToolCall) : Nil
    input = @tool_call_state.input(call).not_nil!
    program = input["program"].as_h
    calls = program["calls"].as_a.map(&.as_h.dup)
    calls.last["started"] = JSON::Any.new(true)
    program = program.merge({"calls" => JSON::Any.new(calls.map { |entry| JSON::Any.new(entry) })})
    @tool_call_state.record_input(call, input.merge({"program" => JSON::Any.new(program)}))
  end
end

class CrystalLLM::Batch
  def self.code_mode_spec_chats(chat : Chat) : Array(Chat)
    normalize_chats([chat.as(Record)])
  end
end

private alias S = ChatCodeModeSpec
private alias CE = CodeExecutionSpec

private def fn(name : String, &body : String, S::Fn -> _) : CrystalLLM::Tool
  S::Fn.new(name, &body)
end

private def exclusive(name : String) : CrystalLLM::Tool
  S::Exclusive.new(name) { |given| given }
end

private def exclusive_gated(name : String) : CrystalLLM::Tool
  S::ExclusiveGated.new(name) { |given| given }
end

private def rendered(chat : CrystalLLM::Chat) : String
  chat.render["tools"].to_json
end

private def code_description(chat : CrystalLLM::Chat) : String
  CE.tool(chat).description.not_nil!
end

private def program_limits(&) : Nil
  yield
ensure
  CrystalLLM::CodeExecution::Program.max_calls = CrystalLLM::CodeExecution::Program::MAX_CALLS
  CrystalLLM::CodeExecution::Program.diverged = CrystalLLM::CodeExecution::Program::DIVERGED
end

describe CrystalLLM::Chat do
  describe "what the model is told" do
    it "moves the tools from the request into the description of run_code" do
      chat = S::Setup.on("gemini", "gemini-2.5-flash")
      chat.with_tools(S::Stock, S::Refund).with_code_execution(tools: true)
      functions = chat.render["tools"].as_a.flat_map { |entry| entry["functionDeclarations"]?.try(&.as_a) || [] of JSON::Any }

      functions.map(&.["name"].as_s).sort.should eq(%w[refund run_code])
      code_description(chat).should contain(%(<tool call="tools.stock"))
      code_description(chat).should contain("The Stock tool")
      code_description(chat).should contain("tools.name(")
    end

    {"anthropic" => "claude-haiku-4-5", "openai" => "gpt-5.6-luna", "gemini" => "gemini-2.5-flash",
     "mistral" => "mistral-small-latest"}.each do |provider, model|
      it "sends #{provider} no code runner of its own" do
        payload = S::Setup.on(provider, model).with_tools(S::Stock).with_code_execution(tools: true).render

        payload.to_json.should_not match(/code_execution_2|programmatic|allowed_callers/)
      end
    end

    it "leaves deferred tools with the model" do
      chat = S::Setup.new.chat
      chat.with_tools(S::Stock).with_tools(S::Pick, defer: true).with_code_execution(tools: true)

      chat.program_tools.keys.should eq(["stock"])
      rendered(chat).should_not contain(%("stock"))
    end

    it "says nothing about tools when only shell can run" do
      chat = S::Setup.new.chat
      chat.with_tools(S::Stock).with_code_execution(tools: true, languages: ["shell"])

      code_description(chat).should_not contain("ToolError")
      rendered(chat).should contain(%("stock"))
    end

    it "lets a tool share its name with a tool choice" do
      chat = S::Setup.new.chat
      chat.with_tools([fn("auto") { |given| given }]).with_code_execution(tools: true).with_tool_options(choice: :auto)

      rendered(chat).should contain("run_code")
    end

    it "refuses to force a call only code can make" do
      chat = S::Setup.new.chat
      chat.with_tools(S::Stock).with_code_execution(tools: true).with_tool_options(choice: "stock")

      expect_raises(ArgumentError, /Choose run_code/) { chat.render }
    end

    it "raises for two tools code would call by one name" do
      chat = S::Setup.new.chat
      chat.with_tools([fn("my-stock") { |given| given }, fn("my_stock") { |given| given }])
        .with_code_execution(tools: true)

      expect_raises(ArgumentError, /Two tools are named my_stock in code/) { chat.program_tools }
    end
  end

  describe "options" do
    it "takes native: only with tools:" do
      chat = S::Setup.new.chat

      expect_raises(ArgumentError, /pass tools: with it/) { chat.with_code_execution(native: true) }
      expect_raises(ArgumentError, /true or false/) { chat.with_code_execution(tools: true, native: 1) }
      chat.with_code_execution(tools: true, native: false).code_execution
        .as(CrystalLLM::CodeExecution::Options).to_h["native"].should eq(false)
    end

    it "batches chats whose code runs here" do
      chat = S::Setup.new.chat
      chat.with_tools(S::Stock).with_code_execution(tools: true).ask_later("Go")

      CrystalLLM::Batch.code_mode_spec_chats(chat).should eq([chat])
    end
  end

  {
    "ruby"       => "puts %w[a bb].sum { |sku| tools.stock(sku: sku)['units'] }",
    "python"     => "print(sum(tools.stock(sku=sku)['units'] for sku in ['a', 'bb']))",
    "javascript" => <<-JAVASCRIPT,
      async function main() {
        const found = await Promise.all(["a", "bb"].map((sku) => tools.stock({ sku })));
        console.log(found.reduce((sum, item) => sum + item.units, 0));
      }
      main();
      JAVASCRIPT
  }.each do |language, code|
    it "lets #{language} call tools and gives the model only what it prints" do
      program = CrystalLLM::CodeExecution::Language[language].program
      pending!("#{program} is not installed") unless Process.find_executable(program)
      setup = S::Setup.new

      setup.start(code, S::Stock.new, language: language)

      setup.report["exit_code"].should eq(0)
      setup.stdout.should eq("3\n")
      S.runs.sort.should eq([%w[stock a], %w[stock bb]])
      setup.chat.messages.count(&.tool_result?).should eq(1)
    end
  end

  it "runs each call through the callbacks and instrumentation of any other" do
    S.ruby!
    setup = S::Setup.new
    seen = [] of {String, String}
    setup.chat.before_tool_call { |call| seen << {"before", call.name} }
    setup.chat.after_tool_result { |result| seen << {"after", result.is_a?(JSON::Any) && result.as_h? ? "Hash" : "String"} }
    setup.chat.around_tool_call do |call, run|
      run.call
      seen << {"around", call.name}
    end
    setup.start("tools.stock(sku: 'a')", S::Stock.new)
    ids = setup.instrumenter.events.select { |event| event[0] == "tool_call.crystal_llm" }
      .map { |event| event[1]["tool_call_id"].to_s }

    seen.should eq([{"before", "run_code"}, {"before", "stock"}, {"around", "stock"}, {"after", "Hash"},
                    {"around", "run_code"}, {"after", "String"}])
    ids.sort.should eq(%w[call_1 call_1/1])
  end

  it "runs parallel calls together when the chat does" do
    S.ruby!
    setup = S::Setup.new
    arrived = 0
    meet = fn("meet") do |who|
      arrived += 1
      until arrived == 2
        CrystalLLM::Support::Cancellation.pause(0.01)
      end
      who
    end
    setup.chat.with_tool_options(concurrency: :fibers)
    setup.start("puts %w[a b].map { |who| Thread.new { tools.meet(given: who) } }.map(&:value).join", meet)

    setup.stdout.should eq("ab\n")
  end

  it "starts a call that arrives while another runs on fibers" do
    S.ruby!
    setup = S::Setup.new
    arrived = 0
    meet = fn("meet") do |who|
      arrived += 1
      until arrived == 2
        CrystalLLM::Support::Cancellation.pause(0.01)
      end
      who
    end
    setup.chat.with_tool_options(concurrency: :fibers)
    setup.start("first = Thread.new { tools.meet(given: 'a') }\nsleep 0.5\n" \
                "puts tools.meet(given: 'b') + first.value", meet)

    setup.stdout.should eq("ba\n")
  end

  it "runs no more calls at once than the chat allows, and an exclusive one alone" do
    S.ruby!
    setup = S::Setup.new
    running = 0
    most = [] of {String, Int32}
    count = ->(given : String) do
      running += 1
      most << {given, running}
      sleep 50.milliseconds
      running -= 1
      given
    end
    shared = fn("shared") { |given| count.call(given) }
    alone = S::Exclusive.new("alone") { |given| count.call(given) }
    setup.chat.with_tool_options(concurrency: :fibers, workers: 2)
    setup.start(<<-RUBY, shared, alone)
      calls = 6.times.map { |i| Thread.new { i == 3 ? tools.alone(given: 'alone') : tools.shared(given: 'shared') } }
      calls.each(&:join)
      RUBY

    most.size.should eq(6)
    most.max_of(&.[1]).should eq(2)
    most.find! { |(given, _)| given == "alone" }[1].should eq(1)
  end

  it "reports output as progress" do
    S.ruby!
    setup = S::Setup.new
    lines = [] of String?
    setup.chat.after_tool_progress { |_, progress| lines << progress.message }
    setup.start("puts 'working'; tools.stock(sku: 'a')", S::Stock.new)

    lines.should eq(["working"])
  end

  describe "results" do
    {"text"                       => { %("text"), %("text") },
     "text that is only a number" => { %("42"), %("42") },
     "a list"                     => { %([1, {"a": 2}]), %([1, {"a" => 2}]) },
     "nothing"                    => {"null", "nil"},
     "a number"                   => {"4", "4"}}.each do |label, (value, inspected)|
      it "returns #{label} as data" do
        S.ruby!
        setup = S::Setup.new
        setup.start("p tools.give(given: 'x')", fn("give") { JSON.parse(value) })

        setup.stdout.delete(' ').should eq("#{inspected}\n".delete(' '))
      end
    end

    it "lets Ruby read a result by String or Symbol" do
      S.ruby!
      setup = S::Setup.new
      setup.start(<<-RUBY, fn("nested") { {a: {b: [{c: 1}]}} })
        result = tools.nested(given: 'x')
        p result[:a]['b'][0][:c], result.dig(:a, :b, 0, :c), result.fetch(:a).key?(:b), result.fetch(:z, 2), result[:z]
        RUBY

      setup.stdout.lines.should eq(%w[1 1 true 2 nil])
    end

    it "returns JSON text as data, as an MCP server gives it" do
      S.ruby!
      setup = S::Setup.new
      setup.start("p tools.give(given: 'x')['units']", fn("give") { %({"units": 3}) })

      setup.stdout.should eq("3\n")
    end

    it "raises ToolError for a result that cannot be written as JSON" do
      S.ruby!
      setup = S::Setup.new
      setup.start("begin; tools.give(given: 'x'); rescue ToolError; puts 'unreadable'; end",
        fn("give") { {bytes: "\xFF"} })

      setup.stdout.should eq("unreadable\n")
    end

    it "raises ToolError for text that is not UTF-8" do
      S.ruby!
      setup = S::Setup.new
      setup.start("begin; tools.give(given: 'x'); rescue ToolError => e; puts e.message; end", fn("give") { "\xFF" })

      setup.stdout.should contain("cannot be written as JSON")
    end

    it "names a file the code cannot read" do
      S.ruby!
      setup = S::Setup.new
      setup.start("puts tools.draw(given: 'x')", fn("draw") { {"Done", CE.attachment("x", "a.png")} })

      setup.stdout.should eq("Done\n\n[a.png: code cannot read this file]\n")
    end

    it "raises ToolError for a tool that answers with an error, and for an unknown tool" do
      S.ruby!
      setup = S::Setup.new
      setup.start("begin; tools.broken(given: 1); rescue ToolError => e; puts e.message; end\ntools.nope",
        fn("broken") { {error: "No stock"} })

      setup.stdout.should eq("No stock\n")
      setup.report["stderr"].as_s.should contain("There is no tool named nope")
      setup.report["completed_calls"].should eq(JSON.parse(%(["broken({\\"given\\":1})"])))
    end

    it "ends the turn for a tool that halts" do
      S.ruby!
      setup = S::Setup.new
      setup.start("puts tools.finish(given: 'x')", fn("finish") { |_given, tool| tool.halt("Bye") })

      setup.stdout.should eq("Bye\n")
      setup.chat.messages.last.finish_reason.should eq("halted")
    end

    it "raises what a tool raises, and stops the program" do
      S.ruby!
      setup = S::Setup.new
      started = Time.instant

      expect_raises(Exception, "Database down") do
        setup.start("tools.failing(given: 'x'); sleep 60", fn("failing") { raise "Database down" })
      end
      (Time.instant - started).should be < 30.seconds
    end
  end

  describe "a call that needs approval" do
    code = "puts tools.stock(sku: 'a')['units']\nputs tools.refund(order: '1')"

    it "pauses the program and carries on without running a finished call again" do
      S.ruby!
      setup = S::Setup.new
      setup.start(code, S::Stock.new, S::Refund.new)
      question = setup.question
      call = question.tool_call.not_nil!

      setup.chat.waiting?.should be_true
      question.approval?.should be_true
      question.id.should eq(call.id)
      {call.name, call.arguments.to_json}.should eq({"refund", %({"order":"1"})})
      S.runs.should eq([%w[stock a]])

      question.approve
      setup.chat.run_tools

      S.runs.should eq([%w[refund 1]])
      setup.stdout.should eq("1\nrefunded 1\n")
    end

    it "takes the id, and the first decision of two" do
      S.ruby!
      setup = S::Setup.new
      setup.start(code, S::Stock.new, S::Refund.new)
      id = setup.question.id
      setup.chat.approve(id)
      setup.chat.decline(id)
      setup.chat.run_tools

      S.runs.should contain(%w[refund 1])
    end

    it "runs with the arguments the person changed and tells the model" do
      S.ruby!
      setup = S::Setup.new
      setup.start(code, S::Stock.new, S::Refund.new)
      setup.chat.approve(setup.question, arguments: json_hash(%({"order": "9"})))
      setup.chat.run_tools

      S.runs.should contain(%w[refund 9])
      setup.report["approval_notes"][0].as_s.should contain(%(changed arguments: {"order":"9"}))
    end

    it "raises ToolError with the note of a declined call" do
      S.ruby!
      setup = S::Setup.new
      setup.start("begin; tools.refund(order: '1'); rescue ToolError => e; puts e.message; end", S::Refund.new)
      setup.chat.decline(setup.question, "Shipped already")
      setup.chat.run_tools

      setup.stdout.should eq("Shipped already\n")
      S.runs.should be_empty
    end

    it "cannot be remembered" do
      S.ruby!
      setup = S::Setup.new
      setup.start(code, S::Stock.new, S::Refund.new)

      expect_raises(ArgumentError, /one at a time/) { setup.question.approve(remember: true) }
      setup.chat.waiting?.should be_true
    end

    it "asks for every parallel call at once" do
      S.ruby!
      setup = S::Setup.new
      setup.start("puts 3.times.map { |i| Thread.new { tools.refund(order: i.to_s) } }.map(&:value)", S::Refund.new)

      setup.chat.pending_questions.size.should eq(3)
      setup.chat.pending_questions.each(&.approve)
      setup.chat.run_tools
      S.runs.sort.should eq([%w[refund 0], %w[refund 1], %w[refund 2]])
    end

    it "follows a block that decides without asking" do
      S.ruby!
      setup = S::Setup.new
      S.decide = Proc(CrystalLLM::ToolCall, Bool?).new { nil }
      setup.start("puts tools.gated(given: 'x')", S::Decided.new("gated") { |given| given })
      setup.chat.waiting?.should be_true

      S.decide = Proc(CrystalLLM::ToolCall, Bool?).new { true }
      setup.chat.run_tools
      setup.stdout.should eq("x\n")
    end

    it "stops a program that makes other calls the second time" do
      S.ruby!
      program_limits do
        CrystalLLM::CodeExecution::Program.diverged = 0.3
        setup = S::Setup.new
        setup.start("tools.stock(sku: Process.clock_gettime(Process::CLOCK_MONOTONIC).to_s); tools.refund(order: '1')",
          S::Stock.new, S::Refund.new)
        setup.question.approve
        setup.chat.run_tools

        S.runs.map(&.first).should eq(["stock"])
        setup.report["error"].as_s.should contain("made different calls")
        setup.report["completed_calls"].as_a.size.should eq(1)
      end
    end

    it "holds a new call until the finished ones are back" do
      S.ruby!
      S.with_marker do |marker|
        setup = S::Setup.new
        setup.start(<<-RUBY, S::Stock.new, S::Refund.new)
          early = Thread.new { tools.stock(sku: 'new')['units'] } if File.exist?(#{marker.inspect})
          sleep 0.3
          puts tools.stock(sku: 'a')['units']
          File.write(#{marker.inspect}, '')
          refund = tools.refund(order: '1')
          puts early.value if early
          puts refund
          RUBY
        setup.chat.approve("call_1/2").run_tools

        setup.stdout.should eq("1\n3\nrefunded 1\n")
        S.runs.should eq([%w[stock a], %w[refund 1], %w[stock new]])
      end
    end

    it "reports the output of a program that runs again once" do
      S.ruby!
      setup = S::Setup.new
      lines = [] of String?
      setup.chat.after_tool_progress { |_, progress| lines << progress.message }
      setup.start("puts 'one'; $stdout.flush; tools.refund(order: '1'); puts 'two'", S::Refund.new)
      setup.chat.approve("call_1/1").run_tools

      lines.should eq(%w[one two])
    end

    it "starts no call once the program is told to stop" do
      S.ruby!
      setup = S::Setup.new
      setup.start(<<-'RUBY', S::Stock.new, S::Refund.new)
        CrystalLLMTools.exchange('{"name":"refund","arguments":{"order":"1"}}')
        CrystalLLMTools.exchange('{"name":"stock","arguments":{"sku":"late"}}')
        RUBY

      setup.questions.should eq(["call_1/1"])
      S.runs.should be_empty
    end

    it "raises ToolError for a call a block denies" do
      S.ruby!
      setup = S::Setup.new
      S.decide = Proc(CrystalLLM::ToolCall, Bool?).new { false }
      setup.start("begin; tools.guarded(given: 'x'); rescue ToolError => e; puts e.message; end",
        S::Decided.new("guarded") { |given| given })

      setup.stdout.should contain("denied the guarded tool call")
      S.runs.should be_empty
    end

    it "returns the Hash a call was declined with" do
      S.ruby!
      setup = S::Setup.new
      setup.start("puts tools.refund(order: '1')['reason']", S::Refund.new)
      setup.chat.decline("call_1/1", {reason: "Shipped already"}).run_tools

      setup.stdout.should eq("Shipped already\n")
    end

    it "asks the tool again about the arguments the person changed" do
      S.ruby!
      setup = S::Setup.new
      S.decide = Proc(CrystalLLM::ToolCall, Bool?).new { |call| false if call.arguments["given"]? == "99" }
      setup.start("begin; tools.capped(given: '1'); rescue ToolError => e; puts e.message; end",
        S::Decided.new("capped") { |given| given })
      setup.chat.approve("call_1/1", arguments: json_hash(%({"given": "99"}))).run_tools

      setup.stdout.should contain("denied the capped tool call")
      S.runs.should be_empty
    end

    it "runs nothing new when the program skips a call it waited for" do
      S.ruby!
      S.with_marker do |marker|
        program_limits do
          CrystalLLM::CodeExecution::Program.diverged = 0.5
          setup = S::Setup.new
          setup.start(<<-RUBY, S::Stock.new, S::Refund.new)
            tools.stock(sku: 'new') if File.exist?(#{marker.inspect})
            File.write(#{marker.inspect}, '')
            tools.refund(order: '1')
            RUBY
          setup.chat.approve("call_1/1").run_tools

          S.runs.should be_empty
          setup.report["error"].as_s?.should_not be_nil
        end
      end
    end

    it "keeps the calls after an exclusive one waiting with it" do
      S.ruby!
      setup = S::Setup.new
      setup.start(<<-RUBY, S::Stock.new, exclusive_gated("page"))
        first = Thread.new { tools.page(given: 'x') }
        sleep 0.15
        puts tools.stock(sku: 'a')['units'], first.value
        RUBY
      before = S.runs
      setup.chat.approve("call_1/1").run_tools

      {before, S.runs}.should eq({[] of Array(String), [%w[page x], %w[stock a]]})
    end

    it "keeps an exclusive call after another that waits" do
      S.ruby!
      setup = S::Setup.new
      setup.start(<<-RUBY, exclusive_gated("first"), exclusive("second"))
        waiting = Thread.new { tools.first(given: 'x') }
        sleep 0.15
        puts tools.second(given: 'y'), waiting.value
        RUBY
      before = S.runs
      setup.chat.approve("call_1/1").run_tools

      {before, S.runs}.should eq({[] of Array(String), [%w[first x], %w[second y]]})
    end

    it "keeps an exclusive call after any call that waits" do
      S.ruby!
      setup = S::Setup.new
      setup.start(<<-RUBY, S::Refund.new, exclusive("page"))
        waiting = Thread.new { tools.refund(order: '1') }
        sleep 0.15
        puts tools.page(given: 'x'), waiting.value
        RUBY
      before = S.runs
      setup.chat.approve("call_1/1").run_tools

      {before, S.runs}.should eq({[] of Array(String), [%w[refund 1], %w[page x]]})
    end

    it "runs an exclusive call before a later one that waits" do
      S.ruby!
      setup = S::Setup.new
      slow = fn("slow") do |given|
        sleep 500.milliseconds
        given
      end
      setup.chat.with_tool_options(concurrency: :fibers)
      setup.start(<<-RUBY, slow, exclusive("page"), S::Refund.new)
        calls = [Thread.new { tools.slow(given: 'a') }]
        sleep 0.15
        calls << Thread.new { tools.page(given: 'b') }
        sleep 0.15
        tools.refund(order: '1')
        RUBY

      S.runs.should eq([%w[slow a], %w[page b]])
      setup.questions.should eq(["call_1/3"])
    end

    it "keeps the first of two decisions made at once" do
      S.ruby!
      setup = S::Setup.new
      setup.start("puts tools.refund(order: '1')", S::Refund.new)
      first, second = setup.question, setup.question
      setup.chat.decline(first)
      setup.chat.approve(second)

      first.response.should_not be_nil
      second.response.should be_nil
    end

    it "keeps a question about a tool the chat no longer has" do
      S.ruby!
      setup = S::Setup.new
      setup.start("tools.refund(order: '1')", S::Stock.new, S::Refund.new)
      setup.chat.with_tools(nil).with_tools(S::Stock)

      setup.questions.should eq(["call_1/1"])
      setup.chat.waiting?.should be_true
    end

    it "answers a call to a namespaced tool" do
      S.ruby!
      setup = S::Setup.new
      setup.start("puts tools.crm_refund(order: '1')", S::CRMRefund.new)
      setup.chat.approve("call_1/1").run_tools

      setup.stdout.should eq("refunded 1\n")
    end

    it "does not repeat a call that was interrupted after the answer" do
      S.ruby!
      setup = S::Setup.new
      setup.start(code, S::Stock.new, S::Refund.new)
      setup.question.approve
      setup.chat.code_mode_spec_interrupt(setup.chat.messages.last.tool_calls.not_nil!["call_1"].not_nil!)
      S.runs
      setup.chat.run_tools

      S.runs.should be_empty
      setup.report["stderr"].as_s.should contain("interrupted")
    end
  end

  it "pauses for a question a tool asks and gives it the answer" do
    S.ruby!
    setup = S::Setup.new
    setup.start("puts tools.pick(what: 'seat')", S::Pick.new)
    question = setup.question

    {question.message, question.approval?, question.tool_call.try(&.name)}.should eq({"Which seat?", false, "pick"})

    question.answer("window")
    setup.chat.run_tools
    setup.stdout.should eq("picked window\n")
  end

  it "gives each question a tool asks its own answer" do
    S.ruby!
    setup = S::Setup.new
    trip = fn("trip") { |_given, tool| "#{tool.ask("From?")} to #{tool.ask("Until?")}" }
    setup.start("puts tools.trip(given: 'x')", trip)
    setup.question.answer("Berlin")
    setup.chat.run_tools
    setup.question.answer("Rome")
    setup.chat.run_tools

    setup.stdout.should eq("Berlin to Rome\n")
  end

  it "runs a tool the person approved for the rest of the chat" do
    S.ruby!
    setup = S::Setup.new
    setup.chat.with_tools(S::Refund)
    setup.chat.add_message(role: :user, content: "Go")
    setup.chat.add_message(ChatSpec.tool_call_message({"call_0", "refund", json_hash(%({"order": "0"}))}))
    setup.chat.approve("call_0", remember: true).run_tools
    setup.start("puts tools.refund(order: '1')", S::Refund.new)

    setup.stdout.should eq("refunded 1\n")
  end

  it "waits for a task while the program runs" do
    S.ruby!
    setup = S::Setup.new
    setup.start("puts tools.slow", S::Slow.new(0.05))

    setup.stdout.should eq("finished\n")
  end

  it "resumes a task only when a worker is free" do
    S.ruby!
    setup = S::Setup.new
    running = 0
    most = 0
    count = -> do
      running += 1
      most = {most, running}.max
      sleep 400.milliseconds
      running -= 1
      nil
    end
    slow = S::Slow.new(0.1, finished: Proc(CrystalLLM::Task, CrystalLLM::ToolResult | CrystalLLM::Task).new do
      count.call
      JSON::Any.new("finished")
    end)
    busy = fn("busy") do |given|
      count.call
      given
    end
    setup.chat.with_tool_options(concurrency: :fibers, workers: 1)
    setup.start(<<-RUBY, slow, busy)
      task = Thread.new { tools.slow }
      sleep 0.05
      puts tools.busy(given: 'x'), task.value
      RUBY

    setup.stdout.should eq("x\nfinished\n")
    most.should eq(1)
  end

  it "finishes a task that started before an exclusive call waits" do
    S.ruby!
    setup = S::Setup.new
    setup.start(<<-RUBY, S::Slow.new(0.6), exclusive_gated("page"))
      task = Thread.new { tools.slow }
      sleep 0.2
      puts tools.page(given: 'x'), task.value
      RUBY
    setup.chat.approve("call_1/2").run_tools

    setup.stdout.should eq("x\nfinished\n")
  end

  it "keeps an exclusive tool on its own" do
    setup = S::Setup.new
    alone = exclusive("alone")
    setup.chat.with_tools([alone]).with_code_execution(tools: [alone])

    CE.tool(setup.chat).exclusive?.should be_true
  end

  it "reports the calls that ran when the program passes its time limit" do
    S.ruby!
    setup = S::Setup.new
    setup.runner.timeout = 4.0
    setup.start("tools.stock(sku: 'a'); sleep 30", S::Stock.new)

    setup.report["error"].as_s.should contain("time limit")
    setup.report["completed_calls"].should eq(JSON.parse(%(["stock({\\"sku\\":\\"a\\"})"])))
  end

  it "stops the program when the chat is cancelled" do
    S.ruby!
    setup = S::Setup.new
    setup.chat.after_tool_result { |result| setup.chat.cancel if result == JSON::Any.new("stopping") }
    started = Time.instant

    expect_raises(CrystalLLM::CancelledError) do
      setup.start("tools.stop(given: 'x'); sleep 60", fn("stop") { JSON::Any.new("stopping") })
    end
    (Time.instant - started).should be < 30.seconds
  end

  it "carries on with a model from another provider" do
    S.ruby!
    RecordedChat.configure("anthropic", "http://127.0.0.1:9")
    setup = S::Setup.new
    setup.start("puts tools.stock(sku: 'abc')['units']", S::Stock.new)
    setup.chat.with_model("claude-haiku-4-5", provider: "anthropic", assume_model_exists: true)

    payload = setup.chat.render
    payload["messages"].to_json.should contain("exit_code")
    payload["tools"].as_a.map(&.["name"].as_s).should eq(["run_code"])
  end

  it "limits the calls of one program" do
    S.ruby!
    program_limits do
      CrystalLLM::CodeExecution::Program.max_calls = 2
      setup = S::Setup.new
      setup.start("3.times { |i| tools.stock(sku: i.to_s) }", S::Stock.new)

      S.runs.size.should eq(2)
      setup.report["stderr"].as_s.should contain("tool calls")
    end
  end

  it "answers a request that is not a call with an error" do
    S.ruby!
    setup = S::Setup.new
    setup.start(<<-RUBY, S::Stock.new)
      %w[nonsense [] {"name":1}].each do |line|
        puts CrystalLLMTools.exchange(line)
      end
      RUBY

    setup.stdout.lines.size.should eq(3)
    setup.stdout.lines.each(&.should(contain("named arguments")))
  end

  describe "when something stops the program" do
    it "raises what a tool raises on fibers, after the calls beside it finish" do
      S.ruby!
      setup = S::Setup.new
      slow = fn("slow") do |given|
        sleep 500.milliseconds
        given
      end
      setup.chat.with_tool_options(concurrency: :fibers)

      expect_raises(Exception, "Database down") do
        setup.start("Thread.new { tools.slow(given: 'x') }\nsleep 0.1\ntools.failing(given: 'x')\nsleep 30",
          fn("failing") { raise "Database down" }, slow)
      end
      S.runs.should eq([%w[slow x]])
    end

    # Tool timeouts come with the rest of the 2.3.0 Chat.
    it "stops its calls on fibers when run_code passes its time limit" do
      S.ruby!
      {% if CrystalLLM::Tool.class.has_method?(:timeout) %}
        setup = S::Setup.new
        setup.chat.with_tool_options(concurrency: :fibers, timeout: 1.5)
        started = Time.instant
        setup.start("tools.stuck(given: 'x')", S::Stuck.new)

        setup.chat.messages.last.content.to_s.should contain("timeout and was stopped")
        (Time.instant - started).should be < 20.seconds
      {% else %}
        pending!("with_tool_options takes no timeout: yet")
      {% end %}
    end

    it "cancels the tasks it waited for" do
      S.ruby!
      setup = S::Setup.new
      setup.runner.timeout = 4.0
      setup.start("tools.slow", S::Slow.new(60.0, counted: true))

      setup.report["error"].as_s.should contain("time limit")
      S.runs.should eq([%w[cancelled]])
    end

    it "cancels a task that waits for a worker" do
      S.ruby!
      setup = S::Setup.new
      slow = S::Slow.new(0.1, counted: true,
        finished: Proc(CrystalLLM::Task, CrystalLLM::ToolResult | CrystalLLM::Task).new { |task| task })
      failing = fn("failing") do
        sleep 600.milliseconds
        raise "Database down"
      end
      setup.chat.with_tool_options(concurrency: :fibers, workers: 1)

      expect_raises(Exception, "Database down") do
        setup.start("Thread.new { tools.slow }\nsleep 0.05\ntools.failing(given: 'x')", slow, failing)
      end
      S.runs.should eq([%w[cancelled]])
    end

    it "raises what the sandbox raises" do
      S.ruby!
      setup = S::Setup.new
      setup.chat.with_tools(S::Stock).with_code_execution(tools: true, languages: ["ruby"])
      CE.tool(setup.chat).languages
      setup.runner.failure = CrystalLLM::ConfigurationError.new("No sandbox here")

      expect_raises(CrystalLLM::ConfigurationError, "No sandbox here") { setup.start("puts 1", S::Stock.new) }
    end

    it "reads no link, pipe, or directory the code leaves as a request" do
      S.ruby!
      CE.with_directory do |directory|
        secret = File.join(directory, "secret")
        File.write(secret, %({"name":"stock","arguments":{"sku":"s"}}))
        setup = S::Setup.new
        setup.start(<<-RUBY, S::Stock.new)
          requests, replies = ENV.values_at('CRYSTAL_LLM_TOOLS_REQUESTS', 'CRYSTAL_LLM_TOOLS_REPLIES')
          ids = %w[a b c].map { |digit| digit * 32 }
          File.symlink(#{secret.inspect}, File.join(requests, "\#{ids[0]}.json"))
          File.mkfifo(File.join(requests, "\#{ids[1]}.json"))
          Dir.mkdir(File.join(requests, "\#{ids[2]}.json"))
          File.write(File.join(requests, 'other.json'), '{"name":"stock","arguments":{"sku":"o"}}')
          paths = ids.map { |id| File.join(replies, "\#{id}.json") }
          sleep 0.01 until paths.all? { |path| File.exist?(path) }
          paths.each { |path| puts File.read(path) }
          puts tools.stock(sku: 'a')['units']
          RUBY

        setup.stdout.lines.first(3).each(&.should(contain("named arguments")))
        S.runs.should eq([%w[stock a]])
      end
    end

    it "keeps the finished calls when a tool raises, for the next run" do
      S.ruby!
      setup = S::Setup.new
      failures = ["Database down"]
      flaky = fn("flaky") { |given| failures.empty? ? given : raise(failures.pop) }

      expect_raises(Exception, "Database down") do
        setup.start("tools.stock(sku: 'a'); puts tools.flaky(given: 'x')", S::Stock.new, flaky)
      end
      setup.chat.pending_tasks.should be_empty
      setup.chat.run_tools

      setup.stdout.should eq("x\n")
      S.runs.should eq([%w[stock a], %w[flaky x]])
    end

    it "answers a request the code takes back before it is read" do
      CE.with_directory do |directory|
        requests, replies = File.join(directory, "requests"), File.join(directory, "replies")
        [requests, replies].each { |path| Dir.mkdir(path) }
        File.write(File.join(requests, "#{"a" * 32}.json"), "")
        File.write(File.join(requests, "#{"b" * 32}.json"), %({"name":"stock","arguments":{"sku":"a"}}))
        events = CrystalLLM::CodeExecution::Bridge::Events.new
        bridge = S::HastyBridge.new(requests, replies, events)

        begin
          event = events.pop(5.seconds).as(CrystalLLM::CodeExecution::Bridge::Request)
          {event.id, event.name}.should eq({"b" * 32, "stock"})
          File.read(File.join(replies, "#{"a" * 32}.json")).should contain("named arguments")
        ensure
          bridge.close
        end
      end
    end

    it "raises when the requests cannot be read" do
      S.ruby!
      setup = S::Setup.new

      expect_raises(File::NotFoundError) do
        setup.start("Dir.rmdir(ENV['CRYSTAL_LLM_TOOLS_REQUESTS']); sleep 30", S::Stock.new)
      end
    end
  end
end
