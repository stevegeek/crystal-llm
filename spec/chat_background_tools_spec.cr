# ported from spec/ruby_llm/chat_background_tools_spec.rb @ ruby_llm 2.3.0
# ruby_llm stubs `provider.complete` and `provider.background_tool_calls?`;
# these examples script the provider and override `background_tool_calls?` in
# a subclass of the chat, as they do to fail saving a result.

require "./spec_helper"
require "./support/chat_helpers"

module ChatBackgroundToolsSpec
  RUNNING = "Build 12 started. The tests are still running."

  # The builds that finished, by id, and the tasks the tool resumed.
  class_getter builds = {} of Int64 => String
  class_getter resumes = [] of Hash(String, JSON::Any)
  class_getter branches = [] of String

  class RunTests < CrystalLLM::Tool
    background
    description "Runs the test suite"

    def self.tool_name : String
      "run_tests"
    end

    def execute
      CrystalLLM::Task.new(status_message: RUNNING, data: {build_id: 12})
    end

    def resume(task : CrystalLLM::Task, arguments : Hash(String, JSON::Any))
      ChatBackgroundToolsSpec.resumes << task.data
      ChatBackgroundToolsSpec.builds[task.data["build_id"].as_i64]? || task
    end
  end

  class InheritedRunTests < RunTests
  end

  class Lookup < CrystalLLM::Tool
    def self.tool_name : String
      "lookup"
    end

    def execute
      "found"
    end
  end

  class TestBranch < CrystalLLM::Tool
    background
    requires_approval
    description "Runs the test suite of a branch"

    def self.tool_name : String
      "test_branch"
    end

    def execute(branch : String)
      CrystalLLM::Task.new(status_message: "Testing #{branch}.", data: {branch: branch})
    end

    def resume(task : CrystalLLM::Task, arguments : Hash(String, JSON::Any))
      ChatBackgroundToolsSpec.branches << arguments["branch"].as_s
      "#{task.data["branch"]} is green"
    end
  end

  class Deploy < CrystalLLM::Tool
    background

    def self.tool_name : String
      "deploy"
    end

    def execute
      CrystalLLM::Task.new(status_message: "Deploy 7 queued", data: {"deploy" => 7})
    end

    def resume(task : CrystalLLM::Task, arguments : Hash(String, JSON::Any))
      "Deployed to #{ask("Which region?", choices: %w[eu us])}"
    end
  end

  class Wipe < CrystalLLM::Tool
    requires_approval

    def self.tool_name : String
      "wipe"
    end

    def execute
      "wiped"
    end
  end

  class FileTicket < CrystalLLM::Tool
    def self.tool_name : String
      "file_ticket"
    end

    def execute
      halt "Filed."
    end
  end

  class ApprovedFileTicket < FileTicket
    requires_approval
  end

  class Approve < CrystalLLM::Tool
    def self.tool_name : String
      "approve"
    end

    def execute
      CrystalLLM::Task.new(status_message: "Waiting for a reviewer")
    end
  end

  class BackgroundChat < CrystalLLM::Chat
    # Whether the provider takes a result later.
    property? background = true
    # A result that fails to be saved.
    property unsaved : String?

    private def background_tool_calls? : Bool
      @background
    end

    private def add_tool_result_message(tool_call : CrystalLLM::ToolCall,
                                        result : CrystalLLM::ToolResult) : CrystalLLM::Message
      raise IO::Error.new("disk full") if @unsaved && result.to_s == @unsaved

      super
    end
  end

  # A chat with *tools*, answered by *responses*, and the requests it sends.
  def self.chat_with(*responses : CrystalLLM::Message, background : Bool = true,
                     tools : Array(CrystalLLM::Tool) = [] of CrystalLLM::Tool) : {BackgroundChat, Array(ChatSpec::Call)}
    requests = ChatSpec.script(responses.to_a)
    chat = BackgroundChat.new(model: "scripted-1").with_tools(RunTests)
    tools.each { |tool| chat.with_tools(tool) }
    chat.background = background
    {chat, requests}
  end

  def self.call_message(id : String, name : String, arguments = {} of String => JSON::Any) : CrystalLLM::Message
    ChatSpec.tool_call_message({id, name, arguments})
  end

  # A message that calls *names*, as "call_0", "call_1", and so on.
  def self.round(*names : String) : CrystalLLM::Message
    calls = names.map_with_index { |name, index| {"call_#{index}", name, {} of String => JSON::Any} }
    ChatSpec.tool_call_message(*calls)
  end

  def self.reply(text : String) : CrystalLLM::Message
    CrystalLLM::Message.new(role: :assistant, content: text, finish_reason: :stop)
  end

  def self.results(messages : Array(CrystalLLM::Message)) : Array(String?)
    messages.select(&.tool_result?).map(&.content)
  end

  def self.sent(requests : Array(ChatSpec::Call)) : Array(CrystalLLM::Message)
    requests.last.messages
  end

  def self.task_tools(chat : CrystalLLM::Chat) : Array(String)
    chat.pending_tasks.map(&.tool_call.not_nil!.name)
  end

  def self.shape(chat : CrystalLLM::Chat) : Array({String, Bool})
    chat.messages.map { |message| {message.role, message.background?} }
  end

  # A chat cancelled while a background call runs and another waits for an
  # approval.
  def self.cancelled_chat : {BackgroundChat, Array(ChatSpec::Call)}
    chat, requests = chat_with(round("run_tests", "file_ticket"), reply("Green."),
      tools: [ApprovedFileTicket.new] of CrystalLLM::Tool)
    chat.ask("Run the tests and file a ticket")
    chat.cancel
    expect_raises(CrystalLLM::CancelledError) { chat.complete }
    {chat, requests}
  end

  def self.should_be_interrupted(contents : Array(String?)) : Nil
    contents.size.should eq(2)
    contents.first.should eq("all green")
    contents.last.to_s.should contain("did not finish")
  end
end

private alias Background = ChatBackgroundToolsSpec

describe CrystalLLM::Chat do
  before_each do
    Background.builds.clear
    Background.resumes.clear
    Background.branches.clear
  end

  it "declares the tool as running in the background" do
    Background::RunTests.background?.should be_true
    Background::RunTests.new.background?.should be_true
    Background::Lookup.new.background?.should be_false
    Background::InheritedRunTests.background?.should be_true
  end

  it "tells the model the call is running and goes on while it runs" do
    chat, requests = Background.chat_with(Background.call_message("call_1", "run_tests"),
      Background.reply("The tests are running."))

    chat.ask("Run the tests").content.should eq("The tests are running.")

    first = chat.messages.find!(&.tool_result?)
    first.background?.should be_true
    first.finish_reason.should eq("background")
    first.content.should eq(Background::RUNNING)
    Background.sent(requests).last.background?.should be_true
    chat.waiting?.should be_true
    chat.complete?.should be_false
    chat.pending_tasks.size.should eq(1)
    task = chat.pending_tasks.first
    task.status.should eq("working")
    task.data.should eq({"build_id" => 12})
    task.tool_call.not_nil!.name.should eq("run_tests")
  end

  it "gives the model the result once the call finishes, in a later round" do
    chat, requests = Background.chat_with(Background.call_message("call_1", "run_tests"),
      Background.reply("The tests are running."), Background.reply("One test failed: test_login."))
    chat.ask("Run the tests")
    Background.resumes.should be_empty

    chat.complete
    chat.waiting?.should be_true
    requests.size.should eq(2)

    Background.builds[12_i64] = "227 passed, 1 failed: test_login"
    added = [] of Int32
    chat.before_message { added << chat.messages.size }
    chat.complete.not_nil!.content.should eq("One test failed: test_login.")
    added.should eq([4, 5])
    Background.sent(requests).select(&.tool_result?).map(&.background?).should eq([true, false])

    results = chat.messages.select(&.tool_result?)
    results.map { |message| {message.provider_call_id, message.background?} }.should eq(
      [{"call_1", true}, {"call_1", false}])
    results.last.content.should eq("227 passed, 1 failed: test_login")
    chat.messages.map(&.role).should eq(%w[user assistant tool assistant tool assistant])
    chat.waiting?.should be_false
    chat.complete?.should be_true
    chat.pending_tasks.should be_empty
    Background.resumes.size.should eq(2)
  end

  it "polls once for a direct follow-up after an assistant reply while the task still runs" do
    chat, requests = Background.chat_with(Background.call_message("call_1", "run_tests"), Background.reply("Running."),
      Background.reply("Still running."))
    chat.ask("Run the tests")

    chat.ask("How did the tests go?").content.should eq("Still running.")
    Background.resumes.size.should eq(1)
    requests.size.should eq(3)
    chat.waiting?.should be_true
  end

  it "keeps a call approved with changed arguments in the background, and notes the arguments on both results" do
    chat, _ = Background.chat_with(
      Background.call_message("call_1", "test_branch", {"branch" => JSON::Any.new("main")}),
      Background.reply("The tests are running."), Background.reply("The branch is green."),
      tools: [Background::TestBranch.new] of CrystalLLM::Tool)
    chat.ask("Test main")
    note = %(The user approved this call with changed arguments: {"branch":"release"})

    chat.approve(chat.pending_questions.first.id.not_nil!, arguments: {branch: "release"}).complete

    first = chat.messages.find!(&.tool_result?)
    first.background?.should be_true
    first.content.should eq("Testing release.\n\n#{note}")
    chat.waiting?.should be_true
    chat.complete.not_nil!.content.should eq("The branch is green.")
    last = chat.messages.reverse.find!(&.tool_result?)
    last.background?.should be_false
    last.content.should eq("release is green\n\n#{note}")
    Background.branches.should eq(["release"])
  end

  it "resumes the call each round while the model works, once a response came since its last result" do
    chat, _ = Background.chat_with(Background.call_message("call_1", "run_tests"),
      Background.call_message("call_2", "lookup"), Background.reply("Both done."),
      tools: [Background::Lookup.new] of CrystalLLM::Tool)
    Background.builds[12_i64] = "all green"

    chat.ask("Run the tests and look it up").content.should eq("Both done.")
    Background.shape(chat).should eq([{"user", false}, {"assistant", false}, {"tool", true}, {"assistant", false},
                                      {"tool", false}, {"tool", false}, {"assistant", false}])
    Background.resumes.size.should eq(1)
  end

  it "offers a wait tool that pauses the chat until a result arrives" do
    chat, requests = Background.chat_with(Background.call_message("call_1", "run_tests"),
      Background.call_message("call_2", "wait"), Background.reply("One test failed."))

    chat.ask("Run the tests")
    requests.first.tools.keys.should contain("wait")
    chat.waiting?.should be_true
    Background.task_tools(chat).sort.should eq(%w[run_tests wait])

    Background.builds[12_i64] = "227 passed, 1 failed"
    chat.complete.not_nil!.content.should eq("One test failed.")
    answers = chat.messages.select(&.tool_result?).skip(1).to_h { |message| {message.provider_call_id, message.content} }
    answers.should eq({"call_1" => "227 passed, 1 failed", "call_2" => "A result arrived."})
  end

  it "answers a wait at once when no call is running" do
    chat, _ = Background.chat_with(Background.call_message("call_2", "wait"), Background.reply("Nothing to wait for."))

    chat.ask("Wait")

    chat.messages.find!(&.tool_result?).content.should eq("No call is running.")
  end

  it "ends the wait when the person sends a message, so the model answers it" do
    chat, _ = Background.chat_with(Background.call_message("call_1", "run_tests"),
      Background.call_message("call_2", "wait"), Background.reply("Still running."))
    chat.ask("Run the tests")

    added = [] of Int32
    chat.before_message { added << chat.messages.size }

    chat.ask("How long will it take?").content.should eq("Still running.")
    wait_index = chat.messages.index! { |message| message.tool_result? && message.provider_call_id == "call_2" }
    added.first.should eq(wait_index)
    Background.task_tools(chat).should eq(["run_tests"])
    chat.messages[wait_index].content.to_s.should start_with("No news.")
    asked = chat.messages[-2]
    {asked.role, asked.content}.should eq({"user", "How long will it take?"})
  end

  it "pauses the call as any task on a provider that cannot take its result later" do
    chat, requests = Background.chat_with(Background.call_message("call_1", "run_tests"), Background.reply("Done"),
      background: false)

    chat.ask("Run the tests")

    chat.waiting?.should be_true
    chat.messages.none?(&.tool_result?).should be_true
    requests.first.tools.keys.should_not contain("wait")
  end

  it "sends a provider that takes one result per call the final result in place of the first" do
    chat, requests = Background.chat_with(Background.call_message("call_1", "run_tests"), Background.reply("Running."),
      Background.reply("Green."), Background.reply("Anything else?"))
    chat.ask("Run the tests")
    Background.builds[12_i64] = "all green"
    chat.complete
    chat.background = false

    chat.ask("Thanks")

    sent = Background.sent(requests)
    Background.results(sent).should eq(["all green"])
    sent.map(&.role).should eq(%w[user assistant tool assistant assistant user])
  end

  it "leaves a background result alone once its call has no task on record" do
    chat, _ = Background.chat_with(Background.reply("Noted."))
    chat.add_message(Background.call_message("call_1", "run_tests"))
    chat.add_message(role: :tool, content: "Started.", tool_call_id: "call_1", finish_reason: :background)
    chat.add_message(Background.reply("The tests are running."))

    chat.waiting?.should be_false
    chat.pending_tasks.should be_empty
  end

  it "delivers a finished result in a later round when saving it failed" do
    chat, _ = Background.chat_with(Background.call_message("call_1", "run_tests"),
      Background.reply("The tests are running."), Background.reply("Green."))
    chat.ask("Run the tests")
    Background.builds[12_i64] = "all green"
    chat.unsaved = "all green"

    expect_raises(IO::Error, "disk full") { chat.complete }

    chat.unsaved = nil
    chat.complete.not_nil!.content.should eq("Green.")
    Background.results(chat.messages).last.should eq("all green")
    chat.pending_tasks.should be_empty
  end

  it "lets the chat go on after a cancel stops a delivery" do
    chat, _ = Background.chat_with(Background.call_message("call_1", "run_tests"),
      Background.reply("The tests are running."), Background.reply("Green."))
    chat.ask("Run the tests")
    Background.builds[12_i64] = "all green"

    chat.cancel
    expect_raises(CrystalLLM::CancelledError) { chat.complete }

    chat.complete.not_nil!.content.should eq("Green.")
  end

  it "asks the person a question from resume, and resumes the call once they answer" do
    chat, _ = Background.chat_with(Background.call_message("call_1", "deploy"), Background.reply("Deploying."),
      Background.reply("Deployed."), tools: [Background::Deploy.new] of CrystalLLM::Tool)
    chat.ask("Deploy")

    chat.complete
    chat.pending_questions.size.should eq(1)
    question = chat.pending_questions.first
    question.tool_call.not_nil!.name.should eq("deploy")
    chat.waiting?.should be_true
    chat.complete
    chat.pending_questions.map(&.id).should eq([question.id])

    chat.answer(question, "eu")
    chat.complete.not_nil!.content.should eq("Deployed.")
    Background.results(chat.messages).last.should eq("Deployed to eu")
  end

  it "lists the question of a background call before the approval of a call the model made later" do
    chat, _ = Background.chat_with(Background.call_message("call_1", "deploy"),
      Background.call_message("call_2", "wipe"),
      tools: [Background::Deploy.new, Background::Wipe.new] of CrystalLLM::Tool)
    chat.ask("Deploy, then wipe the cache")
    chat.complete

    chat.pending_questions.map(&.tool_call.not_nil!.name).should eq(%w[deploy wipe])
  end

  it "waits for a response from the model before a result follows the one that said the call runs" do
    chat, _ = Background.chat_with(Background.round("run_tests", "lookup"), Background.reply("Looked it up."),
      tools: [Background::Lookup.new] of CrystalLLM::Tool)
    Background.builds[12_i64] = "all green"
    tool_results = [] of String
    chat.after_tool_result { |result| tool_results << result.to_s }

    chat.ask("Run the tests and look it up")

    Background.shape(chat).should eq([{"user", false}, {"assistant", false}, {"tool", true}, {"tool", false},
                                      {"assistant", false}])
    tool_results.should eq([Background::RUNNING, "found"])
  end

  context "when the round that started a background call ends the turn" do
    it "keeps polling after a halt and sends just the final results with the next question" do
      chat, requests = Background.chat_with(Background.round("run_tests", "file_ticket", "run_tests"),
        Background.reply("Green."), tools: [Background::FileTicket.new] of CrystalLLM::Tool)
      chat.ask("Run the tests and file a ticket")

      chat.complete
      chat.waiting?.should be_true
      Background.builds[12_i64] = "all green"
      chat.complete.not_nil!.halted?.should be_true
      Background.resumes.size.should eq(4)
      chat.pending_tasks.should be_empty
      requests.size.should eq(1)

      chat.ask("How did the tests go?")
      Background.results(Background.sent(requests)).should eq(["all green", "Filed.", "all green"])
    end

    it "gives a direct follow-up the finished result after a halt" do
      chat, requests = Background.chat_with(Background.round("file_ticket", "run_tests"), Background.reply("Green."),
        tools: [Background::FileTicket.new] of CrystalLLM::Tool)
      chat.ask("File a ticket and run the tests")
      Background.builds[12_i64] = "all green"

      chat.ask("How did the tests go?").content.should eq("Green.")
      requests.size.should eq(2)
      sent = Background.sent(requests)
      Background.results(sent).should eq(["Filed.", "all green"])
      {sent.last.role, sent.last.content}.should eq({"user", "How did the tests go?"})
      Background.resumes.size.should eq(1)
      chat.complete?.should be_true
    end

    it "gives a direct follow-up the finished result after cancellation" do
      chat, requests = Background.cancelled_chat
      Background.builds[12_i64] = "all green"

      chat.ask("How did the tests go?").content.should eq("Green.")
      requests.size.should eq(2)
      Background.should_be_interrupted(Background.results(Background.sent(requests)))
      Background.resumes.size.should eq(1)
      chat.complete?.should be_true
    end

    it "polls only once for a direct follow-up while the task is still running" do
      chat, requests = Background.cancelled_chat
      chat.ask_later("How did the tests go?")
      Background.resumes.should be_empty

      chat.complete

      Background.resumes.size.should eq(1)
      requests.size.should eq(2)
      Background.sent(requests).count(&.background?).should eq(1)
      chat.waiting?.should be_true
    end

    it "gives a provider taking one result per call the finished result with the follow-up" do
      chat, requests = Background.cancelled_chat
      Background.builds[12_i64] = "all green"
      chat.background = false
      chat.queue("Include the numbers", steer: false)

      chat.ask("How did the tests go?").content.should eq("Green.")
      requests.size.should eq(2)
      Background.should_be_interrupted(Background.results(Background.sent(requests)))
      Background.sent(requests).last(2).map(&.content).should eq(["Include the numbers", "How did the tests go?"])
      chat.queued_messages.should be_empty
    end

    it "polls before an in-place summary of a direct follow-up after a halt" do
      chat, requests = Background.chat_with(Background.round("run_tests", "file_ticket"),
        Background.reply("Earlier turns."), Background.reply("Green."),
        tools: [Background::FileTicket.new] of CrystalLLM::Tool)
      chat.add_message(role: :user, content: "Remember the branch name")
      chat.add_message(role: :assistant, content: "Noted.", input_tokens: 200)
      chat.ask("Run the tests and file a ticket")
      Background.builds[12_i64] = "all green"
      chat.with_compaction(at: 10, model: chat.model)

      chat.ask("How did the tests go?").content.should eq("Green.")
      requests.size.should eq(3)
      Background.results(requests[1].messages).should eq(["all green", "Filed."])
      Background.results(requests.last.messages).should eq(["all green", "Filed."])
      Background.resumes.size.should eq(1)
    end

    it "checks again on a single step after a poll left the cancelled turn stopped" do
      chat, requests = Background.cancelled_chat
      chat.complete
      Background.builds[12_i64] = "all green"

      chat.ask_later("How did the tests go?")
      chat.step.as(CrystalLLM::Message).content.should eq("Green.")
      Background.should_be_interrupted(Background.results(Background.sent(requests)))
      Background.resumes.size.should eq(2)
    end

    it "checks again in a copy made while the turn compacts" do
      chat, requests = Background.chat_with(Background.round("run_tests", "file_ticket"),
        Background.reply("Earlier turns."), Background.reply("Green."), Background.reply("Green."),
        tools: [Background::FileTicket.new] of CrystalLLM::Tool)
      chat.add_message(role: :user, content: "Remember the branch name")
      chat.add_message(role: :assistant, content: "Noted.", input_tokens: 200)
      chat.ask("Run the tests and file a ticket")
      copies = [] of CrystalLLM::Chat
      chat.with_compaction(at: 10, model: chat.model)
      chat.after_message { |message| copies << chat.dup if message.compaction? && copies.empty? }
      chat.ask("How did the tests go?")
      Background.builds[12_i64] = "all green"

      copy = copies.first
      copy.pending_tasks.size.should eq(1)
      copy.with_compaction(false).step
      copy.pending_tasks.should be_empty
      Background.results(Background.sent(requests)).should eq(["all green", "Filed."])
    end

    it "collects the result without restarting a cancelled turn" do
      chat, requests = Background.cancelled_chat
      Background.builds[12_i64] = "all green"

      chat.complete

      chat.pending_tasks.should be_empty
      chat.complete?.should be_true
      requests.size.should eq(1)
      chat.messages.select(&.tool_result?).map(&.background?).should eq([true, false, false])
    end

    it "keeps a cancelled turn stopped when its instructions change" do
      chat, requests = Background.cancelled_chat
      Background.builds[12_i64] = "all green"
      chat.with_instructions("Be brief.")
      chat.complete

      chat.pending_tasks.should be_empty
      requests.size.should eq(1)
    end

    it "keeps a turn cancelled in the middle of a reply stopped when the result arrives" do
      partial = CrystalLLM::Message.new(role: :assistant, content: "They are", finish_reason: :cancelled)
      chat, requests = Background.chat_with(Background.round("run_tests"), partial, Background.reply("Green."))
      chat.ask("Run the tests")
      Background.builds[12_i64] = "all green"
      chat.complete

      chat.pending_tasks.should be_empty
      chat.complete?.should be_true
      requests.size.should eq(2)

      chat.ask("How did the tests go?").content.should eq("Green.")
      Background.results(Background.sent(requests)).should contain("all green")
    end

    it "answers a queued message with the result after cancellation" do
      chat, requests = Background.cancelled_chat
      Background.builds[12_i64] = "all green"
      chat.queue("How did the tests go?")

      chat.complete.not_nil!.content.should eq("Green.")
      chat.queued_messages.should be_empty
      Background.should_be_interrupted(Background.results(Background.sent(requests)))
    end
  end

  it "offers no wait tool without a background tool or a running call" do
    ChatSpec.script
    chat = Background::BackgroundChat.new(model: "scripted-1").with_tools(Background::Lookup)

    chat.tools.keys.should eq(["lookup"])
  end

  it "answers a wait the model calls with the call it starts, and waits once the model heard of it" do
    chat, _ = Background.chat_with(Background.round("run_tests", "wait"), Background.call_message("call_3", "wait"),
      Background.reply("Green."))

    chat.ask("Run the tests and wait")

    chat.messages.find! { |message| message.provider_call_id == "call_1" && message.tool_result? }.content
      .should eq(CrystalLLM::Tools::Wait::STARTED)
    chat.waiting?.should be_true
    Background.task_tools(chat).sort.should eq(%w[run_tests wait])

    Background.builds[12_i64] = "all green"
    chat.complete.not_nil!.content.should eq("Green.")
  end

  it "keeps waiting after an earlier result, until another arrives" do
    chat, _ = Background.chat_with(Background.call_message("call_1", "run_tests"),
      Background.call_message("call_3", "run_tests"), Background.call_message("call_2", "wait"),
      Background.reply("Done."))
    Background.builds[12_i64] = "all green"

    chat.ask("Run the tests twice")

    chat.messages.select(&.tool_result?).map { |message| {message.provider_call_id, message.background?} }.should eq(
      [{"call_1", true}, {"call_3", true}, {"call_1", false}])
    chat.waiting?.should be_true
  end

  it "pauses a person behind a paused task that is not a wait" do
    chat, _ = Background.chat_with(Background.call_message("call_1", "approve"),
      tools: [Background::Approve.new] of CrystalLLM::Tool)
    chat.ask("Ship it")

    expect_raises(CrystalLLM::PendingToolCallsError) { chat.ask("Any news?") }
    chat.messages.none?(&.tool_result?).should be_true
  end

  it "leaves other tool results in place for a provider that takes one result per call" do
    chat, requests = Background.chat_with(Background.call_message("call_1", "run_tests"),
      Background.call_message("call_2", "lookup"), Background.reply("Looked it up."),
      Background.reply("Anything else?"), tools: [Background::Lookup.new] of CrystalLLM::Tool)
    chat.ask("Run the tests and look it up")
    chat.background = false

    chat.ask("Thanks")

    Background.results(Background.sent(requests)).should eq([Background::RUNNING, "found"])
  end
end
