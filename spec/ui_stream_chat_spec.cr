# ported from spec/ruby_llm/ui_stream_ai_sdk_spec.rb @ ruby_llm 2.3.0: the
# examples where the stream and a real chat meet over a sandboxed program, a
# background call, or a compaction. `ui_stream_ai_sdk_spec` checks what the
# encoder writes for each on hand-built messages.
require "./spec_helper"
require "./support/ui_streams"
require "./support/fake_sandbox"
require "./support/unsandboxed_runner"

private alias UI = UIStreamSpec
private alias UIStream = CrystalLLM::UIStream

private module Builds
  # The builds that finished, by id.
  class_getter finished = {} of Int64 => String
  # What the `check` tool does at each step.
  class_getter steps = {} of String => Proc(Nil)
end

private class RunTests < CrystalLLM::Tool
  def self.tool_name : String
    "run_tests"
  end

  background
  description "Runs the test suite"

  def execute
    CrystalLLM::Task.new(status_message: "Build 12 started", data: {build_id: 12})
  end

  def resume(task : CrystalLLM::Task, arguments : Hash(String, JSON::Any))
    Builds.finished[task.data["build_id"].as_i64]? || task
  end
end

private class Check < CrystalLLM::Tool
  def self.tool_name : String
    "check"
  end

  description "Checks on the build"
  parameter :step

  def execute(step : String)
    Builds.steps[step].call
    "Checked"
  end
end

# A chat whose provider takes the result of a call later.
private class LateResultChat < CrystalLLM::Chat
  private def background_tool_calls? : Bool
    true
  end
end

private def late_chat(*replies : ChatSpec::Reply) : LateResultChat
  ChatSpec.script(*replies)
  LateResultChat.new(model: UI::MODEL).tap(&.with_tools(RunTests, UI::IssueRefund, Check))
end

private def says(text : String) : UI::Object
  UI.object({messages: [{id: "u1", role: "user", parts: [{type: "text", text: text}]}]})
end

private def send(chat, body : UI::Object) : Array(UI::Object)
  UI.events(UIStream.new(chat, input: UIStream.parse(body, format: :ai_sdk)))
end

# The request a page sends once the person decided the approval in it.
private def decided(chat, approved : Bool = true) : UI::Object
  history = UI.json(UIStream.messages(chat, format: :ai_sdk)).as_a
  last = history.last.as_h
  parts = last["parts"].as_a.map do |part|
    next part unless approval = part["approval"]?

    UI.json(part.as_h.merge(UI.object({state: "approval-responded", approval: approval.as_h.merge(UI.object({approved: approved}))})))
  end
  UI.object({messages: history[0...-1] + [UI.json(last.merge({"parts" => UI.json(parts)}))]})
end

private def types_for(chat, name : String, events : Array(UI::Object)) : Array(String)
  call = chat.messages.flat_map(&.tool_calls.to_a).find! { |found| found.name == name }
  UI.types(events.select { |event| event["toolCallId"]? == call.id })
end

private FOLLOWS = %w[tool-input-start tool-input-available tool-output-available]
private ALONE   = %w[tool-output-available]

private def refund : CrystalLLM::Message
  UI.calling(UI.tool_call("issue_refund", order_id: "42"))
end

private def run_tests : CrystalLLM::Message
  UI.calling(UI.tool_call("run_tests"))
end

# A turn that started the tests, then went on with *reply*; a message is
# queued and the build finishes in the rest of it.
private def queue_after(reply : ChatSpec::Reply) : {LateResultChat, Exception?}
  Builds.steps["finish"] = -> { Builds.finished[12_i64] = "All green"; nil }
  chat = late_chat(run_tests, reply, UI.calling(UI.tool_call("check", step: "finish")), UI.text("Done."))
  error = nil
  begin
    send(chat, says("Run the tests"))
  rescue raised
    error = raised
  end
  chat.queue("Be quick")
  {chat, error}
end

describe CrystalLLM::UIStream do
  before_each do
    UI.reset
    Builds.finished.clear
    Builds.steps.clear
  end

  describe "a call that waits inside a program" do
    before_each do
      pending!("ruby is not on the PATH") unless CrystalLLM::CodeExecution::RubyInstallation::Info.current.prefix
      CrystalLLM.config.sandbox = UnsandboxedRunner.new
    end

    it "is shown, and asks for its approval" do
      chat = UI.chat(UI.calling(UI.tool_call("run_code", code: "tools.issue_refund(order_id: '42')")))
      chat.with_tools(UI::IssueRefund).with_code_execution(tools: [UI::IssueRefund], languages: ["ruby"])

      events = send(chat, says("Refund order 42"))
      question = chat.pending_questions.first

      events.should contain(UI.object({type: "tool-input-available", toolCallId: question.id, toolName: "issue_refund",
                                       input: {order_id: "42"}}))
      events.should contain(UI.object({type: "tool-approval-request", approvalId: question.id, toolCallId: question.id}))
      UI.runs.should be_empty
    end

    {true => "tool-output-available", false => "tool-output-denied"}.each do |approved, type|
      it "ends with #{type} once the person decides" do
        chat = UI.chat(UI.calling(UI.tool_call("run_code", code: "tools.issue_refund(order_id: '42')")), UI.text("Done."))
        chat.with_tools(UI::IssueRefund).with_code_execution(tools: [UI::IssueRefund], languages: ["ruby"])
        send(chat, says("Refund order 42"))
        id = chat.pending_questions.first.id

        settled = send(chat, decided(chat, approved))

        settled.any? { |event| event["type"] == type && event["toolCallId"]? == id }.should be_true
        UI.runs.should eq(approved ? ["42"] : [] of String)
      end
    end
  end

  describe "the result of a call an earlier reply made" do
    it "follows the call, sent again in a step of its own, once a background call finishes" do
      chat = late_chat(run_tests, UI.text("Running."), UI.text("Passed."))
      send(chat, says("Run the tests"))
      Builds.finished[12_i64] = "All green"

      sent = send(chat, says("How did it go?"))

      UI.types(sent).should eq(%w[start start-step tool-input-start tool-input-available tool-output-available
        finish-step start-step text-start text-delta text-end finish-step finish])
      sent[4]["toolCallId"].should eq(sent[3]["toolCallId"])
      sent[4]["output"].should eq("All green")
    end

    it "follows the call when the person's message ends a wait" do
      chat = late_chat(run_tests, UI.calling(UI.tool_call("wait")), UI.text("Still running."))
      send(chat, says("Run the tests"))

      types_for(chat, "wait", send(chat, says("Are you there?"))).should eq(FOLLOWS)
    end

    it "stays when a fallback model takes over the reply after it" do
      chat = late_chat(run_tests, UI.text("Running."), UI.failing("Hel"), UI.text("Hel"))
      send(chat, says("Run the tests"))
      Builds.finished[12_i64] = "All green"
      chat.with_fallbacks("scripted-2")

      UI.types(send(chat, says("Hi"))).should eq(%w[start start-step tool-input-start tool-input-available
        tool-output-available finish-step start-step text-start text-delta reset-step text-start text-delta text-end
        finish-step finish])
    end

    it "follows its call again only when the turn the page continues did not make it" do
      chat = late_chat(run_tests, UI.text("Running."), refund, UI.text("Refunded."))
      send(chat, says("Run the tests"))
      send(chat, says("Refund order 42"))
      Builds.finished[12_i64] = "All green"

      sent = send(chat, decided(chat))

      types_for(chat, "issue_refund", sent).should eq(ALONE)
      types_for(chat, "run_tests", sent).should eq(FOLLOWS)
    end

    it "comes alone when a queued message joins the turn the page continues after an approval" do
      chat, _ = queue_after(refund)

      types_for(chat, "run_tests", send(chat, decided(chat))).should eq(ALONE)
      chat.messages.map(&.content).should contain("Be quick")
      chat.messages.map(&.content).should contain("All green")
    end

    it "comes alone when a queued message joins the turn the page continues after an error" do
      chat, error = queue_after(UI.failing(nil))
      error.should be_a(CrystalLLM::ServerError)

      types_for(chat, "run_tests", send(chat, decided(chat))).should eq(ALONE)
      chat.messages.map(&.content).should contain("Be quick")
      chat.messages.map(&.content).should contain("All green")
    end

    it "comes alone when a queued message joins the turn a block continues" do
      chat, _ = queue_after(refund)
      chat.pending_questions.first.approve
      stream = UIStream.new(chat, format: :ai_sdk) { |chunks| chat.complete(&chunks) }

      types_for(chat, "run_tests", UI.events(stream)).should eq(ALONE)
      chat.messages.map(&.content).should contain("Be quick")
      chat.messages.map(&.content).should contain("All green")
    end

    it "follows the call when a block asks the next question" do
      chat = late_chat(run_tests, UI.text("Running."), UI.text("Passed."))
      send(chat, says("Run the tests"))
      Builds.finished[12_i64] = "All green"
      stream = UIStream.new(chat, format: :ai_sdk) { |chunks| chat.ask("How did it go?", &chunks) }

      types_for(chat, "run_tests", UI.events(stream)).should eq(FOLLOWS)
    end

    it "comes alone for a call the same stream sent, though a queued message joined since" do
      chat = late_chat(run_tests, UI.calling(UI.tool_call("check", step: "queue")),
        UI.calling(UI.tool_call("check", step: "finish")), UI.text("Done."))
      Builds.steps["queue"] = -> { chat.queue("Lint it too"); nil }
      Builds.steps["finish"] = -> { Builds.finished[12_i64] = "All green"; nil }

      sent = send(chat, says("Run the tests"))

      chat.messages.map(&.content).should contain("Lint it too")
      chat.messages.map(&.content).should contain("All green")
      types_for(chat, "run_tests", sent).should eq(FOLLOWS + ALONE)
    end
  end

  it "leaves the summary of a compaction out, live and on reload" do
    chat = UI.chat(UI.text("Hello"), UI.text("Hi again"), UI.text("A summary of the talk"))
    chat.ask("Hi")
    stream = UIStream.new(chat, format: :ai_sdk) do |chunks|
      chat.ask("Again", &chunks)
      chat.compact
    end
    events = UI.events(stream)

    chat.messages.count(&.compaction?).should eq(1)
    UI.pluck(events, "delta").join.should eq("Hi again")
    UI.types(events).count("start-step").should eq(1)
    UIStream.messages(chat, format: :ai_sdk).to_json.should_not contain("A summary")
  end

  it "leaves out an approval's id sent as an answer, and a question's id sent as an approval" do
    chat = UI.chat(refund, UI.calling(UI.tool_call("pick_seat"))).with_tools(UI::IssueRefund, UI::PickSeat)
    send(chat, says("Refund order 42"))
    approval = chat.pending_questions.first
    send(chat, UI.object({messages: [{id: "a1", role: "assistant", parts: [
      {type: "dynamic-tool", toolName: "question", toolCallId: approval.id, state: "output-available",
       input: {} of String => String, output: "yes"},
    ]}]}))

    chat.pending_questions.map(&.id).should eq([approval.id])
    UI.runs.should be_empty

    chat = UI.chat(UI.calling(UI.tool_call("pick_seat"))).with_tools(UI::PickSeat)
    send(chat, says("Book me a seat"))
    question = chat.pending_questions.first
    send(chat, UI.object({messages: [{id: "a1", role: "assistant", parts: [
      {type: "tool-pick_seat", toolCallId: "x", state: "approval-responded", input: {} of String => String,
       approval: {id: question.id, approved: true}},
    ]}]}))

    chat.pending_questions.map(&.id).should eq([question.id])
  end
end
