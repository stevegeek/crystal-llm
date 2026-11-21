require "./spec_helper"
require "./support/chat_helpers"
require "./support/openai_provider"

# ported from spec/ruby_llm/chat_tool_namespaces_spec.rb @ ruby_llm 2.2.3.
#
# ruby_llm drives the Anthropic examples through Anthropic's wire format,
# whose computer and browser toolsets are native namespaces that run a
# response's calls in order. Here `ChatToolNamespacesSpec::Toolsets` stands
# in for it: a scripted provider (see `ChatSpec.script`) whose computer and
# browser namespaces answer with Anthropic's skipped-call errors. The
# examples assert what the chat does (which executor runs, in what order,
# and what each result says) rather than the Anthropic blocks it renders:
# `is_error` is `Message#tool_error_message`, and the `toolset_name` and
# `tools` assertions on Anthropic requests are left out. The examples about
# function names joined for an API without namespaces run on the fake
# provider, which has none, where ruby_llm uses Anthropic (for `crm`) or
# Gemini; the Responses examples run on OpenAI against a local server.
#
# Not ported: "rejects forcing a native member on Anthropic, which cannot
# name one in a tool choice", "keeps a joined-name function deferred for
# tool search", "joins only the namespaces Anthropic has no native form for
# in a replayed turn", and "preserves native identity while assembling input
# fragments" (Anthropic's wire format). The tools of the Task examples are
# subclasses of `Local`, where ruby_llm defines singleton methods.
module ChatToolNamespacesSpec
  HALTS = {
    "computer" => "Not executed: an earlier computer action in this turn failed.",
    "browser"  => "Not executed: an earlier action in this turn failed.",
  }

  class_property executed = [] of String

  # A provider whose computer and browser namespaces run a response's calls
  # in order, as Anthropic's client toolsets do, answered by the scripted
  # provider's script.
  class Toolsets < CrystalLLM::Provider
    protocol :chat, FakeLLM::Chat

    def api_base : String
      "http://127.0.0.1:9/v1"
    end

    def headers : Hash(String, String)
      {} of String => String
    end

    def skipped_tool_call_error(tool_call : CrystalLLM::ToolCall, *, model : CrystalLLM::Model,
                                protocol : String | Symbol | Nil = nil) : String?
      tool_call.namespace.try { |namespace| HALTS[namespace]? }
    end

    def complete(messages : Array(CrystalLLM::Message), *, tools : Hash(String, CrystalLLM::Tool),
                 temperature : Float64?, model : CrystalLLM::Model,
                 provider_options : CrystalLLM::Protocol::Payload = CrystalLLM::Protocol::Payload.new,
                 headers : CrystalLLM::Protocol::Headers = CrystalLLM::Protocol::Headers.new,
                 schema : CrystalLLM::Protocol::Payload? = nil, max_output_tokens : Int? = nil,
                 thinking : CrystalLLM::Thinking::Config? = nil, citations : Bool = false,
                 caching : CrystalLLM::Protocol::Caching = nil, tool_prefs : CrystalLLM::Protocol::Payload? = nil,
                 protocol : String | Symbol | Nil = nil,
                 before_request : Array(CrystalLLM::Protocol::BeforeRequest) = [] of CrystalLLM::Protocol::BeforeRequest,
                 usage_recorder : CrystalLLM::Protocol::UsageRecorder? = nil,
                 progress_recorder : CrystalLLM::Protocol::ProgressRecorder? = nil,
                 provider_tools : Array(CrystalLLM::Tools::ProviderTools::Entry) = [] of CrystalLLM::Tools::ProviderTools::Entry,
                 compaction : CrystalLLM::Protocol::Payload? = nil, end_user : String? = nil,
                 on_chunk : CrystalLLM::Protocol::ChunkHandler? = nil) : CrystalLLM::Message
      ChatSpec::Scripted.new(@config).complete(messages, tools: tools, temperature: temperature, model: model,
        provider_options: provider_options, headers: headers, schema: schema, max_output_tokens: max_output_tokens,
        thinking: thinking, citations: citations, caching: caching, tool_prefs: tool_prefs, protocol: protocol,
        before_request: before_request, usage_recorder: usage_recorder, progress_recorder: progress_recorder,
        provider_tools: provider_tools, compaction: compaction, end_user: end_user, on_chunk: on_chunk)
    end
  end

  # A tool named and namespaced where it is built, as ruby_llm's
  # `local_tool` builds one with Class.new.
  class Local < CrystalLLM::Tool
    def initialize(@name : String, @namespace : String? = nil, @approval : Bool = false,
                   @action : Proc(CrystalLLM::ToolResult)? = nil)
    end

    def name : String
      @name
    end

    def namespace : String?
      @namespace
    end

    def requires_approval?(tool_call : CrystalLLM::ToolCall? = nil) : Bool
      @approval
    end

    def execute
      @action.try(&.call) || "OK"
    end
  end

  # A computer action that asks before it clicks.
  class AskingClick < Local
    def execute
      ChatToolNamespacesSpec.executed << "click" if ask("Unlock the display?", choices: %w[yes no]) == "yes"
      "OK"
    end
  end

  class_property resumed = [] of Hash(String, JSON::Any)

  class NamespacedTask < CrystalLLM::Task
  end

  # A computer action that pauses on a task, and finishes once resumed.
  class PausingScreenshot < Local
    def execute
      CrystalLLM::Task.new(status: :input_required, data: {run_id: 7})
    end

    def task(state : Hash(String, JSON::Any), *, tool_call : CrystalLLM::ToolCall? = nil) : CrystalLLM::Task
      NamespacedTask.load(state, tool_call: tool_call)
    end

    def resume(task : CrystalLLM::Task, arguments : Hash(String, JSON::Any))
      ChatToolNamespacesSpec.resumed << task.data
      "Screenshot ready"
    end
  end

  # A computer action that pauses on a plain task it does not load itself.
  class GenericScreenshot < Local
    def execute
      CrystalLLM::Task.new(status: :input_required, data: {run_id: 7})
    end
  end

  # A computer action that pauses on a task an MCP server runs.
  class RemoteScreenshot < Local
    def execute
      CrystalLLM::MCP::Task.new(nil, {"taskId" => JSON::Any.new("remote-task"), "status" => JSON::Any.new("input_required")})
    end

    def task(state : Hash(String, JSON::Any), *, tool_call : CrystalLLM::ToolCall? = nil) : CrystalLLM::Task
      CrystalLLM::MCP::Task.load(nil, state, tool_call: tool_call)
    end
  end

  # An ordinary tool of the same name, which must never load the task.
  class WrongTaskExecutor < Local
    def task(state : Hash(String, JSON::Any), *, tool_call : CrystalLLM::ToolCall? = nil) : CrystalLLM::Task
      raise "Wrong task executor"
    end
  end

  class Screenshot < CrystalLLM::Tool
    namespace "computer"

    def self.tool_name : String
      "screenshot"
    end
  end

  class ScreenshotChild < Screenshot
  end

  class CrmLookup < CrystalLLM::Tool
    namespace "crm"

    def self.tool_name : String
      "lookup"
    end
  end

  class ComputerScreenshot < CrystalLLM::Tool
    namespace "computer"

    def self.tool_name : String
      "screenshot"
    end
  end

  class PlainScreenshot < CrystalLLM::Tool
    def self.tool_name : String
      "screenshot"
    end
  end

  def self.local_tool(name : String, namespace : String? = nil, approval : Bool = false) : Local
    Local.new(name, namespace, approval)
  end

  def self.local_tool(name : String, namespace : String? = nil, approval : Bool = false, &action : -> _) : Local
    Local.new(name, namespace, approval, -> { CrystalLLM::Tool.result(action.call).as(CrystalLLM::ToolResult) })
  end

  def self.call(id : String, name : String, namespace : String? = nil) : CrystalLLM::ToolCall
    CrystalLLM::ToolCall.new(id: id, name: name, namespace: namespace)
  end

  def self.turn(*calls : CrystalLLM::ToolCall) : CrystalLLM::Message
    CrystalLLM::Message.new(role: :assistant, content: "", tool_calls: calls.to_a, input_tokens: 10,
      output_tokens: 2)
  end

  def self.finish : CrystalLLM::Message
    CrystalLLM::Message.new(role: :assistant, content: "Done", input_tokens: 10, output_tokens: 2)
  end

  def self.stub_turns(*replies : CrystalLLM::Message) : Array(ChatSpec::Call)
    calls = ChatSpec.script(replies.to_a)
    CrystalLLM::Provider.register(:toolsets, Toolsets)
    calls
  end

  def self.chat : CrystalLLM::Chat
    CrystalLLM.chat(model: "toolsets-1", provider: :toolsets, assume_model_exists: true)
  end

  def self.results(chat : CrystalLLM::Chat) : Array(CrystalLLM::Message)
    chat.messages.select(&.tool_result?)
  end

  def self.openai_chat(base : String? = nil) : CrystalLLM::Chat
    CrystalLLM::Provider.register(:openai, CrystalLLM::Providers::OpenAI)
    CrystalLLM.config.openai_api_key = "test-key"
    CrystalLLM.config.openai_api_base = base.try { |url| "#{url}/v1" }
    CrystalLLM.config.max_retries = 0
    CrystalLLM.chat(model: "gpt-5.6-luna", provider: :openai, protocol: :responses)
  end

  def self.response(id : String, output) : FakeLLM::Reply
    FakeLLM.json({id: id, status: "completed", model: "gpt-5.6-luna", output: output,
                  usage: {input_tokens: 10, output_tokens: 2}})
  end

  def self.responses_answer
    [{type: "message", role: "assistant", content: [{type: "output_text", text: "Done"}]}]
  end
end

describe CrystalLLM::Chat do
  before_each do
    ChatToolNamespacesSpec.executed.clear
    ChatToolNamespacesSpec.resumed.clear
  end

  it "preserves a native member identity in typed calls and serialized transcripts" do
    ChatToolNamespacesSpec.stub_turns(ChatToolNamespacesSpec.turn(
      ChatToolNamespacesSpec.call("native", "screenshot", "computer")))

    reply = ChatToolNamespacesSpec.chat.ask_later("Inspect").generate
    tool_call = reply.tool_calls.values.first
    restored = CrystalLLM::Message.new(JSON.parse(reply.to_h.to_json).as_h)

    tool_call.namespace.should eq("computer")
    restored.tool_calls.values.first.to_h.should eq(tool_call.to_h)
    reply.raw_content.should be_nil
  end

  it "routes native and ordinary calls with the same member name to different executors" do
    executed = ChatToolNamespacesSpec.executed
    native = ChatToolNamespacesSpec.local_tool("screenshot", "computer") do
      executed << "native"
      "Native"
    end
    ordinary = ChatToolNamespacesSpec.local_tool("screenshot") do
      executed << "ordinary"
      "Ordinary"
    end
    calls = ChatToolNamespacesSpec.stub_turns(
      ChatToolNamespacesSpec.turn(ChatToolNamespacesSpec.call("native", "screenshot", "computer"),
        ChatToolNamespacesSpec.call("ordinary", "screenshot")),
      ChatToolNamespacesSpec.finish)
    chat = ChatToolNamespacesSpec.chat

    chat.with_tools(native, ordinary).ask("Inspect")

    executed.should eq(%w[native ordinary])
    chat.tools.keys.sort.should eq(%w[computer_screenshot screenshot])
    calls.first.tools.values.map { |tool| {tool.namespace, tool.name} }.should eq([{"computer", "screenshot"},
                                                                                   {nil, "screenshot"}])
    ChatToolNamespacesSpec.results(chat).map(&.content).should eq(%w[Native Ordinary])
  end

  it "returns screenshot attachments with the native result identity" do
    image = CrystalLLM::Attachment.new(IO::Memory.new("synthetic image"), filename: "screen.png")
    native = ChatToolNamespacesSpec.local_tool("screenshot", "computer") { image }
    ChatToolNamespacesSpec.stub_turns(
      ChatToolNamespacesSpec.turn(ChatToolNamespacesSpec.call("native", "screenshot", "computer")),
      ChatToolNamespacesSpec.finish)
    chat = ChatToolNamespacesSpec.chat

    chat.with_tools(native).ask("Inspect")

    result = ChatToolNamespacesSpec.results(chat).first
    result.provider_call_id.should eq("native")
    result.attachments.map(&.filename).should eq(["screen.png"])
    result.tool_error_message.should be_nil
  end

  it "does not route a namespaced call to an ordinary same-name tool when its executor is absent" do
    executed = ChatToolNamespacesSpec.executed
    ordinary = ChatToolNamespacesSpec.local_tool("screenshot") do
      executed << "ordinary"
      "Wrong executor"
    end
    ChatToolNamespacesSpec.stub_turns(
      ChatToolNamespacesSpec.turn(ChatToolNamespacesSpec.call("native", "screenshot", "computer")),
      ChatToolNamespacesSpec.finish)
    chat = ChatToolNamespacesSpec.chat

    chat.with_tools(ordinary).ask("Inspect")

    executed.should be_empty
    ChatToolNamespacesSpec.results(chat).first.tool_error_message.should_not be_nil
  end

  it "runs ordered native calls sequentially even when ordinary tools use threads" do
    executed = ChatToolNamespacesSpec.executed
    first = ChatToolNamespacesSpec.local_tool("left_click", "computer") do
      executed << "start"
      sleep 20.milliseconds
      executed << "finish"
      "OK"
    end
    second = ChatToolNamespacesSpec.local_tool("screenshot", "computer") do
      executed << "screenshot"
      "OK"
    end
    ChatToolNamespacesSpec.stub_turns(
      ChatToolNamespacesSpec.turn(ChatToolNamespacesSpec.call("first", "left_click", "computer"),
        ChatToolNamespacesSpec.call("second", "screenshot", "computer")),
      ChatToolNamespacesSpec.finish)
    chat = ChatToolNamespacesSpec.chat

    chat.with_tools(first, second).with_tool_options(concurrency: :fibers).ask("Inspect")

    executed.should eq(%w[start finish screenshot])
  end

  it "answers every later action as not executed after a recoverable failure" do
    executed = ChatToolNamespacesSpec.executed
    first = ChatToolNamespacesSpec.local_tool("left_click", "computer") do
      executed << "click"
      {error: "Click failed"}
    end
    second = ChatToolNamespacesSpec.local_tool("screenshot", "computer") do
      executed << "screenshot"
      "OK"
    end
    calls = ChatToolNamespacesSpec.stub_turns(
      ChatToolNamespacesSpec.turn(ChatToolNamespacesSpec.call("first", "left_click", "computer"),
        ChatToolNamespacesSpec.call("second", "screenshot", "computer")),
      ChatToolNamespacesSpec.finish)
    chat = ChatToolNamespacesSpec.chat

    chat.with_tools(first, second).with_tool_options(concurrency: :fibers).ask("Inspect")

    executed.should eq(["click"])
    results = calls.last.messages.select(&.tool_result?)
    results.map(&.tool_error_message.nil?).should eq([false, false])
    results.last.tool_error_message.should eq("Not executed: an earlier computer action in this turn failed.")
  end

  it "does not execute a later action while an earlier approval is pending" do
    executed = ChatToolNamespacesSpec.executed
    first = ChatToolNamespacesSpec.local_tool("left_click", "computer", approval: true) do
      executed << "click"
      "OK"
    end
    second = ChatToolNamespacesSpec.local_tool("screenshot", "computer") do
      executed << "screenshot"
      "OK"
    end
    ChatToolNamespacesSpec.stub_turns(
      ChatToolNamespacesSpec.turn(ChatToolNamespacesSpec.call("first", "left_click", "computer"),
        ChatToolNamespacesSpec.call("second", "screenshot", "computer")),
      ChatToolNamespacesSpec.finish)
    chat = ChatToolNamespacesSpec.chat
    chat.with_tools(first, second).ask("Inspect")

    executed.should be_empty
    chat.approve(chat.pending_questions.find!(&.approval?))
    chat.complete

    executed.should eq(%w[click screenshot])
  end

  it "holds later members behind a member paused on input while other calls proceed" do
    executed = ChatToolNamespacesSpec.executed
    paused = ChatToolNamespacesSpec::AskingClick.new("left_click", "computer")
    later = ChatToolNamespacesSpec.local_tool("screenshot", "computer") { executed << "screenshot"; "OK" }
    lookup = ChatToolNamespacesSpec.local_tool("lookup") { executed << "lookup"; "OK" }
    publish = ChatToolNamespacesSpec.local_tool("publish", approval: true) { executed << "publish"; "OK" }
    calls = ChatToolNamespacesSpec.stub_turns(
      ChatToolNamespacesSpec.turn(ChatToolNamespacesSpec.call("first", "left_click", "computer"),
        ChatToolNamespacesSpec.call("second", "screenshot", "computer"),
        ChatToolNamespacesSpec.call("third", "lookup"), ChatToolNamespacesSpec.call("fourth", "publish")),
      ChatToolNamespacesSpec.finish)
    chat = ChatToolNamespacesSpec.chat

    chat.with_tools(paused, later, lookup, publish).ask("Inspect")
    executed.should eq(%w[lookup])

    chat.approve(chat.pending_questions.find!(&.approval?)).complete
    executed.should eq(%w[lookup publish])
    (chat.waiting? && chat.pending_questions.reject(&.approval?).any?).should be_true

    chat.pending_questions.first.answer("yes")
    chat.complete
    executed.should eq(%w[lookup publish click screenshot])
    calls.size.should eq(2)
  end

  it "answers denied and skipped actions without requiring approval to skip the rest" do
    executed = ChatToolNamespacesSpec.executed
    first = ChatToolNamespacesSpec.local_tool("left_click", "computer", approval: true) do
      executed << "click"
      "OK"
    end
    second = ChatToolNamespacesSpec.local_tool("screenshot", "computer", approval: true) do
      executed << "screenshot"
      "OK"
    end
    calls = ChatToolNamespacesSpec.stub_turns(
      ChatToolNamespacesSpec.turn(ChatToolNamespacesSpec.call("first", "left_click", "computer"),
        ChatToolNamespacesSpec.call("second", "screenshot", "computer")),
      ChatToolNamespacesSpec.finish)
    chat = ChatToolNamespacesSpec.chat
    chat.with_tools(first, second).ask("Inspect")

    chat.decline(chat.pending_questions.find!(&.approval?))
    chat.complete

    executed.should be_empty
    chat.complete?.should be_true
    calls.last.messages.select(&.tool_result?).map(&.tool_error_message.nil?).should eq([false, false])
  end

  it "preserves failure ordering through a serialized mid-round restart" do
    executed = ChatToolNamespacesSpec.executed
    native = ChatToolNamespacesSpec.local_tool("screenshot", "computer") do
      executed << "screenshot"
      "OK"
    end
    ChatToolNamespacesSpec.stub_turns(
      ChatToolNamespacesSpec.turn(ChatToolNamespacesSpec.call("first", "left_click", "computer"),
        ChatToolNamespacesSpec.call("second", "screenshot", "computer")))
    chat = ChatToolNamespacesSpec.chat
    reply = chat.with_tools(native).ask_later("Inspect").generate
    first = reply.tool_calls.values.first
    chat.add_message(role: :tool, content: {error: "Click failed"}.to_json, tool_call_id: first.id)
    restored = ChatToolNamespacesSpec.chat.with_tools(native)
    restored.messages = JSON.parse(chat.messages.map(&.to_h).to_json).as_a.map(&.as_h)

    restored.run_tools

    executed.should be_empty
    restored.messages.last.tool_error_message.should eq("Not executed: an earlier computer action in this turn failed.")
  end

  it "does not reuse remembered approvals in another namespace" do
    executed = ChatToolNamespacesSpec.executed
    native = ChatToolNamespacesSpec.local_tool("screenshot", "computer", approval: true) do
      executed << "native"
      "OK"
    end
    browser = ChatToolNamespacesSpec.local_tool("screenshot", "browser", approval: true) do
      executed << "browser"
      "OK"
    end
    ChatToolNamespacesSpec.stub_turns(
      ChatToolNamespacesSpec.turn(ChatToolNamespacesSpec.call("first", "screenshot", "computer")),
      ChatToolNamespacesSpec.finish,
      ChatToolNamespacesSpec.turn(ChatToolNamespacesSpec.call("second", "screenshot", "browser")))
    chat = ChatToolNamespacesSpec.chat
    chat.with_tools(native, browser).ask("Inspect")
    chat.approve(chat.pending_questions.find!(&.approval?), remember: true).complete

    chat.ask("Inspect another environment")

    executed.should eq(["native"])
    chat.pending_questions.map(&.tool_call.try(&.namespace)).should eq(["browser"])
  end

  it "does not remember an approval for a qualified-looking ordinary tool registered later" do
    executed = ChatToolNamespacesSpec.executed
    native = ChatToolNamespacesSpec.local_tool("screenshot", "computer", approval: true)
    ordinary = ChatToolNamespacesSpec.local_tool("computer_screenshot", approval: true) do
      executed << "ordinary"
      "OK"
    end
    ChatToolNamespacesSpec.stub_turns(
      ChatToolNamespacesSpec.turn(ChatToolNamespacesSpec.call("first", "screenshot", "computer")),
      ChatToolNamespacesSpec.finish,
      ChatToolNamespacesSpec.turn(ChatToolNamespacesSpec.call("second", "computer_screenshot")))
    chat = ChatToolNamespacesSpec.chat
    chat.with_tools(native).ask("Inspect")
    chat.approve(chat.pending_questions.find!(&.approval?), remember: true).complete
    chat.with_tools(nil).with_tools(ordinary)

    chat.ask("Use the other tool")

    executed.should be_empty
    chat.pending_questions.map(&.tool_call.try(&.name)).should eq(["computer_screenshot"])
  end

  it "routes the same member name independently in two native groups" do
    executed = ChatToolNamespacesSpec.executed
    computer = ChatToolNamespacesSpec.local_tool("screenshot", "computer") { executed << "computer"; "OK" }
    browser = ChatToolNamespacesSpec.local_tool("screenshot", "browser") { executed << "browser"; "OK" }
    calls = ChatToolNamespacesSpec.stub_turns(
      ChatToolNamespacesSpec.turn(ChatToolNamespacesSpec.call("first", "screenshot", "computer"),
        ChatToolNamespacesSpec.call("second", "screenshot", "browser")),
      ChatToolNamespacesSpec.finish)
    chat = ChatToolNamespacesSpec.chat

    chat.with_tools(computer, browser).ask("Inspect")

    executed.should eq(%w[computer browser])
    calls.last.messages.select(&.tool_result?).map(&.provider_call_id).should eq(%w[first second])
  end

  it "inherits and resets a tool namespace through the existing class configuration pattern" do
    parent = ChatToolNamespacesSpec::Screenshot
    child = ChatToolNamespacesSpec::ScreenshotChild

    child.namespace.should eq("computer")
    child.namespace(nil)
    child.new.namespace.should be_nil
    parent.namespace.should eq("computer")
  end

  it "joins a namespace into the function name on a protocol without namespaces" do
    grouped = ChatToolNamespacesSpec.local_tool("lookup", "crm")
    other = ChatSpec.chat.with_tools(grouped)

    other.render["tools"].should eq(["crm_lookup"])
  end

  it "calls a namespaced Anthropic function by its joined name and keeps its namespace" do
    executed = ChatToolNamespacesSpec.executed
    grouped = ChatToolNamespacesSpec.local_tool("lookup", "crm") do
      executed << "crm"
      "CRM answer"
    end
    ChatSpec.with_server(FakeLLM.message("", tool_calls: [ChatSpec.tool_call("crm", "crm_lookup")]),
      FakeLLM.message("Done")) do |requests|
      chat = CrystalLLM.chat(model: "fake-1")

      chat.with_tools(grouped).ask("Find customer")

      executed.should eq(["crm"])
      ChatSpec.payload(requests.first)["tools"].should eq(["crm_lookup"])
      call = chat.messages[1].tool_calls.values.first
      {call.name, call.namespace}.should eq({"lookup", "crm"})
      replayed = ChatSpec.payload(requests.last)["messages"][1]["tool_calls"][0]
      replayed["name"].should eq("crm_lookup")
    end
  end

  it "forces a namespaced function by its joined name where the namespace is joined" do
    payload = ChatSpec.chat.with_tools(ChatToolNamespacesSpec::CrmLookup)
      .with_tool_options(choice: ChatToolNamespacesSpec::CrmLookup).render

    payload["tool_choice"].should eq("crm_lookup")
  end

  it "rejects forcing a namespaced function on Responses, which cannot name one in a tool choice" do
    other = ChatToolNamespacesSpec.openai_chat
    other.with_tools(ChatToolNamespacesSpec::CrmLookup).with_tool_options(choice: ChatToolNamespacesSpec::CrmLookup)

    expect_raises(CrystalLLM::Error, /crm_lookup/) { other.render }
  end

  it "counts tokens with namespaced tools under their joined names" do
    ChatSpec.with_server(FakeLLM.json({tokens: 12})) do |requests|
      chat = CrystalLLM.chat(model: "fake-1").with_tools(ChatToolNamespacesSpec.local_tool("lookup", "crm"))
      chat.add_message(role: :user, content: "Hi")

      chat.count_tokens.should eq(12)

      ChatSpec.payload(requests.first)["tools"].should eq(["crm_lookup"])
    end
  end

  it "refuses a namespaced tool whose joined name another tool already has" do
    chat = ChatSpec.chat
    expect_raises(ArgumentError, /Two tools are named crm_lookup/) do
      chat.with_tools(ChatToolNamespacesSpec.local_tool("crm_lookup"), ChatToolNamespacesSpec.local_tool("lookup", "crm"))
    end
  end

  it "still forces an ordinary tool next to namespaced members" do
    chat = ChatSpec.chat.with_tools(ChatToolNamespacesSpec::PlainScreenshot, ChatToolNamespacesSpec::ComputerScreenshot)

    chat.with_tool_options(choice: ChatToolNamespacesSpec::PlainScreenshot).render["tool_choice"].should eq("screenshot")
  end

  it "replays namespaced history by joined names on a protocol without namespaces" do
    other = ChatSpec.chat
    member = CrystalLLM::ToolCall.new(id: "native", name: "screenshot", namespace: "computer")
    other.add_message(role: :user, content: "Inspect")
    other.add_message(role: :assistant, content: nil, tool_calls: [member])
    other.add_message(role: :tool, content: "OK", tool_call_id: member.id)

    names = other.render["messages"].as_a.flat_map { |message| message["tool_calls"]?.try(&.as_a) || [] of JSON::Any }
      .map(&.["name"])

    names.should eq(["computer_screenshot"])
    member.name.should eq("screenshot")
  end

  it "uses the browser halt text for a skipped member without invoking it" do
    executed = ChatToolNamespacesSpec.executed
    native = ChatToolNamespacesSpec.local_tool("screenshot", "browser") { executed << "browser"; "OK" }
    calls = ChatToolNamespacesSpec.stub_turns(
      ChatToolNamespacesSpec.turn(ChatToolNamespacesSpec.call("first", "missing", "browser"),
        ChatToolNamespacesSpec.call("second", "screenshot", "browser")),
      ChatToolNamespacesSpec.finish)
    chat = ChatToolNamespacesSpec.chat

    chat.with_tools(native).ask("Inspect")

    executed.should be_empty
    calls.last.messages.select(&.tool_result?).last.tool_error_message
      .should eq("Not executed: an earlier action in this turn failed.")
  end

  it "uses the same namespace for Responses function groups and local routing" do
    executed = ChatToolNamespacesSpec.executed
    native = ChatToolNamespacesSpec.local_tool("lookup", "crm") { executed << "crm"; "CRM answer" }
    ordinary = ChatToolNamespacesSpec.local_tool("lookup") { executed << "ordinary"; "Wrong executor" }
    first = ChatToolNamespacesSpec.response("resp_first", [{type: "function_call", call_id: "lookup_1",
                                                            name: "lookup", namespace: "crm", arguments: "{}"}])
    final = ChatToolNamespacesSpec.response("resp_final", ChatToolNamespacesSpec.responses_answer)
    OpenAISpec.with_base([first, final]) do |base, requests|
      other = ChatToolNamespacesSpec.openai_chat(base).with_tools(native, ordinary)

      other.ask("Find customer")

      executed.should eq(["crm"])
      namespace = ChatSpec.payload(requests.first)["tools"].as_a.find! { |definition| definition["type"] == "namespace" }
      namespace["name"].should eq("crm")
      namespace["tools"].as_a.map(&.["name"]).should eq(["lookup"])
      other.messages[1].tool_calls.values.first.namespace.should eq("crm")
    end
  end

  it "replays a call to a deferred function under the namespace tool search loads it in" do
    weather = ChatToolNamespacesSpec.local_tool("weather_lookup")
    other = ChatToolNamespacesSpec.openai_chat
      .with_tools(weather, defer: true).with_tools(ChatToolNamespacesSpec.local_tool("stock_price"))
    calls = %w[weather_lookup stock_price].map do |name|
      CrystalLLM::ToolCall.new(id: name, provider_call_id: name, name: name)
    end
    other.add_message(role: :user, content: "Weather and stocks?")
    other.add_message(role: :assistant, content: "", tool_calls: calls)

    replayed = other.render["input"].as_a.select { |item| item["type"]? == "function_call" }

    replayed.map { |item| {item["name"].as_s, item["namespace"]?.try(&.as_s?)} }
      .should eq([{"weather_lookup", "weather_lookup"}, {"stock_price", nil}])
  end

  it "runs a deferred function that Responses tool search calls under a namespace of its own name" do
    executed = ChatToolNamespacesSpec.executed
    weather = ChatToolNamespacesSpec.local_tool("weather_lookup") { executed << "weather"; "Sunny" }
    search = [
      {type: "tool_search_call", id: "tsc_1", call_id: nil, execution: "server", status: "completed",
       arguments: {paths: ["weather_lookup"]}},
      {type: "tool_search_output", id: "tso_1", call_id: nil, execution: "server", status: "completed",
       tools: [{type: "function", name: "weather_lookup", parameters: {type: "object", properties: {} of String => String}}]},
    ]
    output = JSON.parse(search.to_json).as_a
    output << JSON.parse({type: "function_call", id: "fc_1", call_id: "weather_1", name: "weather_lookup",
                          namespace: "weather_lookup", arguments: "{}"}.to_json)
    replies = [ChatToolNamespacesSpec.response("resp_fixture", output),
               ChatToolNamespacesSpec.response("resp_fixture", ChatToolNamespacesSpec.responses_answer)]
    OpenAISpec.with_base(replies) do |base, requests|
      other = ChatToolNamespacesSpec.openai_chat(base)
        .with_tools(weather, ChatToolNamespacesSpec.local_tool("stock_price"), defer: true)

      other.ask("What is the weather?")

      executed.should eq(["weather"])
      call = other.messages[1].tool_calls.values.first
      {call.name, call.namespace}.should eq({"weather_lookup", nil})
      replayed = ChatSpec.payload(requests.last)["input"].as_a.find! { |item| item["type"]? == "function_call" }
      replayed["name"].should eq("weather_lookup")
      replayed["namespace"].should eq("weather_lookup")
    end
  end

  it "keeps a Responses namespace that differs from the name of a function outside any namespace" do
    executed = ChatToolNamespacesSpec.executed
    ordinary = ChatToolNamespacesSpec.local_tool("lookup") { executed << "ordinary"; "Wrong executor" }
    replies = [ChatToolNamespacesSpec.response("resp_fixture", [{type: "function_call", call_id: "lookup_1",
                                                                 name: "lookup", namespace: "crm", arguments: "{}"}]),
               ChatToolNamespacesSpec.response("resp_fixture", ChatToolNamespacesSpec.responses_answer)]
    OpenAISpec.with_base(replies) do |base|
      other = ChatToolNamespacesSpec.openai_chat(base).with_tools(ordinary)

      other.ask("Find customer")

      executed.should be_empty
      other.messages[1].tool_calls.values.first.namespace.should eq("crm")
    end
  end

  it "keeps a Responses namespace the request declared, though named like its member" do
    executed = ChatToolNamespacesSpec.executed
    namespaced = ChatToolNamespacesSpec.local_tool("lookup", "lookup") { executed << "namespaced"; "Namespaced" }
    ordinary = ChatToolNamespacesSpec.local_tool("lookup") { executed << "ordinary"; "Wrong executor" }
    replies = [ChatToolNamespacesSpec.response("resp_fixture", [{type: "function_call", call_id: "lookup_1",
                                                                 name: "lookup", namespace: "lookup", arguments: "{}"}]),
               ChatToolNamespacesSpec.response("resp_fixture", ChatToolNamespacesSpec.responses_answer)]
    OpenAISpec.with_base(replies) do |base|
      other = ChatToolNamespacesSpec.openai_chat(base).with_tools(namespaced, ordinary)

      other.ask("Find customer")

      executed.should eq(["namespaced"])
      other.messages[1].tool_calls.values.first.namespace.should eq("lookup")
    end
  end

  it "runs every Responses namespace call after an earlier one fails" do
    executed = ChatToolNamespacesSpec.executed
    failing = ChatToolNamespacesSpec.local_tool("lookup", "crm") { {error: "Not found"} }
    later = ChatToolNamespacesSpec.local_tool("orders", "crm") { executed << "orders"; "Orders" }
    other = ChatToolNamespacesSpec.openai_chat.with_tools(failing, later)
    output = [{"lookup_1", "lookup"}, {"orders_1", "orders"}]
    other.add_message(role: :user, content: "Find customer")
    other.add_message(CrystalLLM::Message.new(role: :assistant, content: nil,
      tool_calls: output.map { |(id, name)| CrystalLLM::ToolCall.new(provider_call_id: id, name: name, namespace: "crm") }))

    other.run_tools

    executed.should eq(["orders"])
  end

  it "describes a Responses namespace with the description its tools declare" do
    described = ChatToolNamespacesSpec::CrmLookup
    described.namespace("crm", description: "Customer records")
    other = ChatToolNamespacesSpec.openai_chat

    group = other.with_tools([ChatToolNamespacesSpec.local_tool("orders", "crm"), described.new]).render["tools"].as_a

    group.size.should eq(1)
    group.first["type"].should eq("namespace")
    group.first["name"].should eq("crm")
    group.first["description"].should eq("Customer records")
    group.first["tools"].as_a.map(&.["name"]).should eq(%w[orders lookup])
  ensure
    ChatToolNamespacesSpec::CrmLookup.namespace("crm")
  end

  it "leaves the description out of a Responses namespace none of its tools describe" do
    other = ChatToolNamespacesSpec.openai_chat

    group = other.with_tools(ChatToolNamespacesSpec.local_tool("lookup", "crm")).render["tools"].as_a

    group.size.should eq(1)
    group.first.as_h.has_key?("description").should be_false
  end

  it "adds tool search when a Responses namespace contains a deferred member" do
    native = ChatToolNamespacesSpec.local_tool("lookup", "crm")
    other = ChatToolNamespacesSpec.openai_chat.with_tools(native, defer: true)

    payload = other.render

    payload["tools"].as_a.any? { |tool| tool["type"]? == "tool_search" }.should be_true
    payload["tools"][0]["tools"][0]["defer_loading"].should eq(true)
  end

  it "does not use a qualified-looking ordinary call to invoke a native executor" do
    executed = ChatToolNamespacesSpec.executed
    native = ChatToolNamespacesSpec.local_tool("screenshot", "computer") { executed << "native"; "Wrong executor" }
    ChatToolNamespacesSpec.stub_turns(ChatToolNamespacesSpec.turn(ChatToolNamespacesSpec.call("ordinary",
      "computer_screenshot")), ChatToolNamespacesSpec.finish)
    chat = ChatToolNamespacesSpec.chat

    chat.with_tools(native).ask("Inspect")

    executed.should be_empty
  end

  it "restores and resumes a namespaced task through its own executor" do
    native = ChatToolNamespacesSpec::PausingScreenshot.new("screenshot", "computer")
    ordinary = ChatToolNamespacesSpec::WrongTaskExecutor.new("screenshot")
    ChatToolNamespacesSpec.stub_turns(ChatToolNamespacesSpec.turn(
      ChatToolNamespacesSpec.call("native", "screenshot", "computer")), ChatToolNamespacesSpec.finish)
    chat = ChatToolNamespacesSpec.chat

    chat.with_tools(native, ordinary).ask("Inspect")

    chat.pending_tasks.size.should eq(1)
    task = chat.pending_tasks.first
    task.class.should eq(ChatToolNamespacesSpec::NamespacedTask)
    task.tool_call.not_nil!.namespace.should eq("computer")
    chat.complete.not_nil!.content.should eq("Done")
    ChatToolNamespacesSpec.resumed.should eq([{"run_id" => JSON::Any.new(7_i64)}])
    chat.messages.find!(&.tool_result?).content.should eq("Screenshot ready")
  end

  it "restores a generic task after its namespaced executor is removed" do
    native = ChatToolNamespacesSpec::GenericScreenshot.new("screenshot", "computer")
    ChatToolNamespacesSpec.stub_turns(ChatToolNamespacesSpec.turn(
      ChatToolNamespacesSpec.call("native", "screenshot", "computer")))
    chat = ChatToolNamespacesSpec.chat
    chat.with_tools(native).ask("Inspect")
    chat.with_tools(nil)

    chat.pending_tasks.size.should eq(1)
    task = chat.pending_tasks.first

    task.class.should eq(CrystalLLM::Task)
    task.status.should eq("input_required")
    task.data.should eq({"run_id" => JSON::Any.new(7_i64)})
    task.tool_call.not_nil!.namespace.should eq("computer")
  end

  it "preserves an MCP task after its namespaced executor is removed" do
    native = ChatToolNamespacesSpec::RemoteScreenshot.new("screenshot", "computer")
    ChatToolNamespacesSpec.stub_turns(ChatToolNamespacesSpec.turn(
      ChatToolNamespacesSpec.call("native", "screenshot", "computer")))
    chat = ChatToolNamespacesSpec.chat
    chat.with_tools(native).ask("Inspect")
    chat.with_tools(nil)

    chat.pending_tasks.size.should eq(1)
    task = chat.pending_tasks.first

    task.class.should eq(CrystalLLM::MCP::Task)
    task.as(CrystalLLM::MCP::Task).id.should eq("remote-task")
    task.status.should eq("input_required")
    task.tool_call.not_nil!.namespace.should eq("computer")
  end
end
