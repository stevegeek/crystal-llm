# ported from spec/ruby_llm/tool_rescue_from_spec.rb @ ruby_llm 2.3.0: the
# examples that run the tool through a chat (spec/tool_rescue_from_spec.cr
# has those that need none, and the Tool-level forms of these). ruby_llm
# stubs `provider.complete`; these examples script the provider instead.
# Handlers are declared when a class is defined, so each example has its
# own tool class, and each MCP example its own MCP class; the parent class
# reopened after its subclass stands in for `parent.rescue_from` called
# later. `resume` receives the model's arguments as a Hash. Not ported:
# "validates its arguments as Agent.rescue_from does" and "leaves a call you
# make yourself to you" of the Tool examples (no chat; the first is a compile
# error here), the `:threads` form of "sends the handler result to the
# model" (Crystal runs tool calls concurrently only as fibers: "threads"
# raises ArgumentError), and "runs a
# handler declared on Tool after CodeExecution is defined" of "code
# execution": handlers are declared at compile time, so one on Tool would stay
# on every tool of the suite, where ruby_llm restores them after the example
# ("gives subclasses the handlers their parents declare, even after the
# subclass is defined" covers the lookup). Handlers on MCP::Tool and
# CodeExecution, which are as permanent, take exceptions only this file raises.

require "./spec_helper"
require "./support/chat_helpers"
require "./support/fake_sandbox"

module ChatToolRescueFromSpec
  class Failing < CrystalLLM::Tool
    def self.tool_name : String
      "lookup"
    end

    def execute
      raise RuntimeError.new("the service broke")
    end
  end

  class NamedHandler < Failing
    rescue_from RuntimeError, with: :handle

    private def handle(error)
      {error: "Failed: #{error.message}"}
    end
  end

  class ZeroArityHandler < Failing
    rescue_from RuntimeError, with: :handle

    private def handle
      "handled"
    end
  end

  class BlockHandler < Failing
    rescue_from(RuntimeError) { |error| "#{name}: #{error.message}" }
  end

  class LastWins < Failing
    rescue_from(Exception) { "general" }
    rescue_from(RuntimeError) { "specific" }
  end

  class RateLimited < Failing
    rescue_from("CrystalLLM::MissingSpecError", "CrystalLLM::RateLimitError") { "named" }

    def execute
      raise CrystalLLM::RateLimitError.new("slow down")
    end
  end

  class Unmatched < Failing
    rescue_from(ArgumentError) { "unused" }
  end

  class Reraising < Failing
    class_property runs = 0

    rescue_from(RuntimeError) do |error|
      Reraising.runs += 1
      raise error
    end
  end

  class HaltingHandler < Failing
    rescue_from(RuntimeError) { halt "stopped" }
  end

  class Booking < CrystalLLM::Tool
    rescue_from(Exception) { "swallowed" }

    def self.tool_name : String
      "booking"
    end

    def execute
      ask("Window or aisle?")
    end
  end

  class AskingHandler < CrystalLLM::Tool
    rescue_from(RuntimeError) { "Retry: #{ask("Try another date?", choices: %w[yes no])}" }

    def self.tool_name : String
      "booking"
    end

    def execute
      raise RuntimeError.new("sold out")
    end
  end

  class AskingTwice < CrystalLLM::Tool
    rescue_from(RuntimeError) { "#{ask("Seat?")} then #{ask("Meal?")}" }

    def self.tool_name : String
      "booking"
    end

    def execute
      raise RuntimeError.new("no #{ask("Date?")}")
    end
  end

  class Cancelled < Failing
    rescue_from(Exception) { "swallowed" }

    def execute
      raise CrystalLLM::CancelledError.new
    end
  end

  class Parent < Failing
  end

  class Child < Parent
  end

  class Parent
    rescue_from(RuntimeError) { "added later" }
  end

  class OverridingParent < Failing
  end

  class OverridingChild < OverridingParent
    rescue_from(RuntimeError) { "from the child" }
  end

  class OverridingParent
    rescue_from(RuntimeError) { "from the parent" }
  end

  class OverridesCall < CrystalLLM::Tool
    rescue_from(RuntimeError) { |error| "Recovered: #{error.message}" }

    def self.tool_name : String
      "lookup"
    end

    def call(arguments : Hash(String, JSON::Any), *, tool_call : CrystalLLM::ToolCall? = nil) : CrystalLLM::ToolResult
      raise RuntimeError.new("call broke")
    end
  end

  class Flaky < Failing
    rescue_from(RuntimeError) { |error| {error: error.message} }
  end

  class Steady < CrystalLLM::Tool
    def self.tool_name : String
      "steady"
    end

    def execute
      "fine"
    end
  end

  class Recovering < Failing
    rescue_from(RuntimeError) { "recovered" }
  end

  class Signature < CrystalLLM::Tool
    rescue_from(RuntimeError) { |error| "Resume failed: #{error.message}" }

    def self.tool_name : String
      "signature"
    end

    def execute
      CrystalLLM::Task.new(status: :working)
    end

    def resume(task : CrystalLLM::Task, arguments : Hash(String, JSON::Any))
      raise RuntimeError.new("envelope missing")
    end
  end

  class Envelope < CrystalLLM::Tool
    parameter :envelope

    def self.tool_name : String
      "signature"
    end

    def execute(envelope : String)
      CrystalLLM::Task.new(status: :working, data: {"envelope" => envelope})
    end

    def resume(task : CrystalLLM::Task, arguments : Hash(String, JSON::Any))
      "Signed #{arguments["envelope"]}"
    end
  end

  # A laptop that is asleep: it lists one tool and fails every call with a
  # JSON-RPC error. It records the params of each call.
  class Asleep < CrystalLLM::MCP::Transport
    getter calls = [] of JSON::Any

    def request(message : Message, *, version : String? = nil, timeout : Float64? = nil,
                headers : Hash(String, String) = {} of String => String, &on_notification : Message ->) : Message
      # The block is called somewhere: without that, Crystal 1.21's code
      # generator crashes on this file.
      on_notification.call(message) if message["method"]? == "notifications/none"
      calls << message["params"] if message["method"]? == "tools/call"
      case message["method"]?.try(&.as_s?)
      when "server/discover" then result(message, JSON.parse(%({"supportedVersions": ["2026-07-28"]})))
      when "tools/list"      then result(message, JSON.parse(%({"tools": [{"name": "read_notes", "inputSchema": {}}]})))
      else
        {"jsonrpc" => JSON::Any.new("2.0"), "id" => message["id"],
         "error" => JSON.parse(%({"code": -32000, "message": "Asleep"}))}
      end
    end

    def notify(message : Message, *, version : String? = nil) : Nil
    end

    def cancel(notification : Message, *, version : String? = nil) : Nil
    end

    def close : Nil
    end

    private def result(message : Message, value : JSON::Any) : Message
      {"jsonrpc" => JSON::Any.new("2.0"), "id" => message["id"], "result" => value}
    end
  end

  class_property laptop_transport = Asleep.new

  class Laptop < CrystalLLM::MCP
    transport { ChatToolRescueFromSpec.laptop_transport }
    inputs owner : String
    settings.default_name = "laptop"
  end

  class FailingLaptop < Laptop
    settings.default_name = "laptop"
    rescue_from CrystalLLM::MCP::Error, with: :laptop_failed

    private def laptop_failed(error)
      {error: "#{owner}'s laptop: #{error.message}"}
    end
  end

  class ParentLaptop < Laptop
    settings.default_name = "laptop"
  end

  class ChildLaptop < ParentLaptop
    settings.default_name = "laptop"
  end

  class ParentLaptop
    rescue_from(CrystalLLM::MCP::Error) { "from the parent" }
  end

  class HandledLaptop < Laptop
    settings.default_name = "laptop"
    rescue_from(CrystalLLM::MCP::Error) { "handled" }
  end

  class SwallowingLaptop < Laptop
    settings.default_name = "laptop"
    rescue_from(CrystalLLM::MCP::Error) { "swallowed" }
  end

  # What only the handlers below, on MCP::Tool and CodeExecution, take.
  class Unplugged < CrystalLLM::MCP::Error
  end

  class BrokenSandbox < Exception
  end

  # A laptop whose tool calls fail with an exception of their own.
  class Pulled < Asleep
    def request(message : Message, *, version : String? = nil, timeout : Float64? = nil,
                headers : Hash(String, String) = {} of String => String, &on_notification : Message ->) : Message
      raise Unplugged.new("Unplugged") if message["method"]? == "tools/call"
      super(message, version: version, timeout: timeout, headers: headers) { |notification| on_notification.call(notification) }
    end
  end

  class PulledLaptop < CrystalLLM::MCP
    transport { Pulled.new }
    inputs owner : String
    settings.default_name = "laptop"
  end

  class HandledPulledLaptop < PulledLaptop
    settings.default_name = "laptop"
    rescue_from(CrystalLLM::MCP::Error) { "from the server" }
  end

  def self.mcp_result_of(mcp : CrystalLLM::MCP) : String?
    ChatSpec.script(calls("read_notes"), answer)
    chat = ChatSpec.scripted_chat.with_mcp(mcp)
    chat.ask("Read my notes")
    results = results(chat)
    results.size.should eq(1)
    results.first
  end

  def self.calls(*names : String) : CrystalLLM::Message
    tool_calls = names.to_a.map_with_index do |name, index|
      CrystalLLM::ToolCall.new(id: "call_#{index}", name: name, arguments: {} of String => JSON::Any)
    end
    CrystalLLM::Message.new(role: :assistant, content: "", tool_calls: tool_calls)
  end

  def self.answer : CrystalLLM::Message
    CrystalLLM::Message.new(role: :assistant, content: "done", input_tokens: 1, output_tokens: 1)
  end

  def self.results(chat : CrystalLLM::Chat) : Array(String?)
    chat.messages.select(&.tool_result?).map(&.content)
  end

  def self.chat_with(tool : T.class, name : String = "lookup") : CrystalLLM::Chat forall T
    ChatSpec.script(calls(name), answer)
    ChatSpec.scripted_chat.with_tools(tool)
  end

  def self.result_of(tool : T.class, name : String = "lookup") : String? forall T
    chat = chat_with(tool, name)
    chat.ask("Go")
    results = results(chat)
    results.size.should eq(1)
    results.first
  end
end

class CrystalLLM::MCP::Tool
  rescue_from(ChatToolRescueFromSpec::Unplugged) { |error| "#{name}: #{error.message}" }
end

class CrystalLLM::CodeExecution
  rescue_from(ChatToolRescueFromSpec::BrokenSandbox) { |error| {error: "The sandbox failed: #{error.message}"} }
end

describe CrystalLLM::Tool do
  describe ".rescue_from" do
    it "returns the named handler result as the call result" do
      ChatToolRescueFromSpec.result_of(ChatToolRescueFromSpec::NamedHandler)
        .should eq(%({"error":"Failed: the service broke"}))
    end

    it "calls a zero-arity handler without arguments" do
      ChatToolRescueFromSpec.result_of(ChatToolRescueFromSpec::ZeroArityHandler).should eq("handled")
    end

    it "runs a block handler on the tool instance" do
      ChatToolRescueFromSpec.result_of(ChatToolRescueFromSpec::BlockHandler).should eq("lookup: the service broke")
    end

    it "prefers the handler declared last" do
      ChatToolRescueFromSpec.result_of(ChatToolRescueFromSpec::LastWins).should eq("specific")
    end

    it "looks up exception classes named as Strings when an exception is raised" do
      ChatToolRescueFromSpec.result_of(ChatToolRescueFromSpec::RateLimited).should eq("named")
    end

    it "raises exceptions no handler matches" do
      expect_raises(RuntimeError, "the service broke") do
        ChatToolRescueFromSpec.result_of(ChatToolRescueFromSpec::Unmatched)
      end
    end

    it "raises what a handler re-raises, running the handler once" do
      ChatToolRescueFromSpec::Reraising.runs = 0

      expect_raises(RuntimeError, "the service broke") do
        ChatToolRescueFromSpec.result_of(ChatToolRescueFromSpec::Reraising)
      end
      ChatToolRescueFromSpec::Reraising.runs.should eq(1)
    end

    it "lets a handler end the turn with halt" do
      calls = ChatSpec.script(ChatToolRescueFromSpec.calls("lookup"), ChatToolRescueFromSpec.answer)
      chat = ChatSpec.scripted_chat.with_tools(ChatToolRescueFromSpec::HaltingHandler)

      chat.ask("Go")

      chat.messages.last.content.should eq("stopped")
      chat.messages.last.finish_reason.should eq("halted")
      calls.size.should eq(1)
    end

    it "leaves questions from ask to the chat" do
      chat = ChatToolRescueFromSpec.chat_with(ChatToolRescueFromSpec::Booking, "booking")

      chat.ask("Go")

      chat.pending_questions.map(&.message).should eq(["Window or aisle?"])
    end

    it "lets a handler ask, and reads its answer when the call runs again" do
      chat = ChatToolRescueFromSpec.chat_with(ChatToolRescueFromSpec::AskingHandler, "booking")

      chat.ask("Go")
      chat.answer(chat.pending_questions.first.id, "yes").complete

      ChatToolRescueFromSpec.results(chat).should eq(["Retry: yes"])
    end

    it "counts a handler question after the questions execute asked" do
      chat = ChatToolRescueFromSpec.chat_with(ChatToolRescueFromSpec::AskingTwice, "booking")

      chat.ask("Go")
      %w[Monday aisle pasta].each do |reply|
        chat.pending_questions.size.should eq(1)
        chat.answer(chat.pending_questions.first.id, reply).complete
      end

      ChatToolRescueFromSpec.results(chat).should eq(["aisle then pasta"])
    end

    it "leaves cancellations alone" do
      expect_raises(CrystalLLM::CancelledError) do
        ChatToolRescueFromSpec.result_of(ChatToolRescueFromSpec::Cancelled)
      end
    end

    it "gives subclasses the handlers their parents declare, even after the subclass is defined" do
      ChatToolRescueFromSpec.result_of(ChatToolRescueFromSpec::Child).should eq("added later")
    end

    it "prefers a subclass handler to its parent one" do
      ChatToolRescueFromSpec.result_of(ChatToolRescueFromSpec::OverridingChild).should eq("from the child")
    end

    it "covers a tool that overrides call" do
      ChatToolRescueFromSpec.result_of(ChatToolRescueFromSpec::OverridesCall).should eq("Recovered: call broke")
    end
  end

  describe "in a chat" do
    it "raises a tool exception without a handler, as before" do
      chat = ChatToolRescueFromSpec.chat_with(ChatToolRescueFromSpec::Failing)

      expect_raises(RuntimeError, "the service broke") { chat.ask("Go") }
    end

    [nil, "fibers"].each do |mode|
      it "sends the handler result to the model with #{mode || "sequential"} tool calls" do
        ChatSpec.script(ChatToolRescueFromSpec.calls("lookup", "steady"), ChatToolRescueFromSpec.answer)
        chat = ChatSpec.scripted_chat
          .with_tools(ChatToolRescueFromSpec::Flaky, ChatToolRescueFromSpec::Steady)
          .with_tool_options(concurrency: mode)

        response = chat.ask("Go")

        response.content.should eq("done")
        ChatToolRescueFromSpec.results(chat).sort_by(&.to_s).should eq([%({"error":"the service broke"}), "fine"].sort)
      end
    end

    it "reports the handler result to after_tool_result" do
      seen = [] of CrystalLLM::Tool::Content
      chat = ChatToolRescueFromSpec.chat_with(ChatToolRescueFromSpec::Recovering)
        .after_tool_result { |result| seen << result }

      chat.ask("Go")

      seen.should eq(["recovered"])
    end

    it "handles an exception from resume" do
      chat = ChatToolRescueFromSpec.chat_with(ChatToolRescueFromSpec::Signature, "signature")

      chat.ask("Go")
      chat.complete

      ChatToolRescueFromSpec.results(chat).should eq(["Resume failed: envelope missing"])
    end

    it "resumes with the model arguments" do
      call = CrystalLLM::ToolCall.new(id: "call_0", name: "signature", arguments: {"envelope" => JSON::Any.new("E-1")})
      ChatSpec.script(CrystalLLM::Message.new(role: :assistant, content: "", tool_calls: [call]),
        ChatToolRescueFromSpec.answer)
      chat = ChatSpec.scripted_chat.with_tools(ChatToolRescueFromSpec::Envelope)

      chat.ask("Go")
      chat.complete

      ChatToolRescueFromSpec.results(chat).should eq(["Signed E-1"])
    end
  end

  describe "MCP tools" do
    before_each { ChatToolRescueFromSpec.laptop_transport = ChatToolRescueFromSpec::Asleep.new }

    it "gives the model a server error without a handler" do
      ChatSpec.script(ChatToolRescueFromSpec.calls("read_notes"), ChatToolRescueFromSpec.answer)
      chat = ChatSpec.scripted_chat.with_mcp(ChatToolRescueFromSpec::Laptop.new(owner: "Ada"))

      chat.ask("Read my notes")

      chat.messages.find!(&.role.==("tool")).content.to_s.should contain("Asleep")
    end

    it "runs a handler declared on the MCP class on the MCP instance" do
      ChatToolRescueFromSpec.mcp_result_of(ChatToolRescueFromSpec::FailingLaptop.new(owner: "Ada"))
        .should eq(%({"error":"Ada's laptop: Asleep"}))
    end

    it "gives MCP subclasses the handlers of their parent, even after the subclass is defined" do
      ChatToolRescueFromSpec.mcp_result_of(ChatToolRescueFromSpec::ChildLaptop.new(owner: "Ada"))
        .should eq("from the parent")
    end

    it "falls back to handlers declared on MCP::Tool" do
      ChatToolRescueFromSpec.mcp_result_of(ChatToolRescueFromSpec::PulledLaptop.new(owner: "Ada"))
        .should eq("read_notes: Unplugged")
    end

    it "prefers the MCP class handler to the MCP::Tool one" do
      ChatToolRescueFromSpec.mcp_result_of(ChatToolRescueFromSpec::HandledPulledLaptop.new(owner: "Ada"))
        .should eq("from the server")
    end

    it "sends the server the model arguments, without the tool call" do
      call = CrystalLLM::ToolCall.new(id: "call_0", name: "read_notes", arguments: {"day" => JSON::Any.new("today")})
      ChatSpec.script(CrystalLLM::Message.new(role: :assistant, content: "", tool_calls: [call]),
        ChatToolRescueFromSpec.answer)
      chat = ChatSpec.scripted_chat.with_mcp(ChatToolRescueFromSpec::HandledLaptop.new(owner: "Ada"))

      chat.ask("Read my notes")

      ChatToolRescueFromSpec.laptop_transport.calls.map(&.["arguments"]).should eq([JSON.parse(%({"day": "today"}))])
    end

    it "leaves a call you make yourself to you" do
      tool = ChatToolRescueFromSpec::SwallowingLaptop.new(owner: "Ada").tools.first

      expect_raises(CrystalLLM::MCP::Error, /Asleep/) { tool.call({} of String => JSON::Any) }
    end
  end

  describe "code execution" do
    it "runs a handler declared on CodeExecution" do
      call = CrystalLLM::ToolCall.new(id: "call_0", name: "run_code",
        arguments: {"language" => JSON::Any.new("ruby"), "code" => JSON::Any.new("puts 1")})
      ChatSpec.script(CrystalLLM::Message.new(role: :assistant, content: "", tool_calls: [call]),
        ChatToolRescueFromSpec.answer)
      broken = FakeSandbox.new(handler: ->(_run : FakeSandbox::Run) { raise ChatToolRescueFromSpec::BrokenSandbox.new("no space") })
      chat = CrystalLLM.context { |config| config.sandbox = broken }.chat(model: "scripted-1").with_code_execution

      chat.ask("Run it")

      ChatToolRescueFromSpec.results(chat).should eq([%({"error":"The sandbox failed: no space"})])
    end

    it "raises without a handler, as before" do
      call = CrystalLLM::ToolCall.new(id: "call_0", name: "run_code",
        arguments: {"language" => JSON::Any.new("ruby"), "code" => JSON::Any.new("puts 1")})
      ChatSpec.script(CrystalLLM::Message.new(role: :assistant, content: "", tool_calls: [call]),
        ChatToolRescueFromSpec.answer)
      broken = FakeSandbox.new(handler: ->(_run : FakeSandbox::Run) { raise "the sandbox broke" })
      chat = CrystalLLM.context { |config| config.sandbox = broken }.chat(model: "scripted-1").with_code_execution

      expect_raises(Exception, "the sandbox broke") { chat.ask("Run it") }
    end
  end
end
