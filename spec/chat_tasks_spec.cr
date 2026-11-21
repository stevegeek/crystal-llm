# ported from spec/ruby_llm/chat_tasks_spec.rb @ ruby_llm 2.2.3. ruby_llm
# stubs `provider.complete`; these examples script the provider instead.
# The tool reads the approvals and records its resumes through class
# properties, and `resume` receives the arguments as a Hash.

require "./spec_helper"
require "./support/chat_helpers"

module ChatTasksSpec
  class_property approvals = {} of Int64 => Bool
  class_property resumes = [] of {Hash(String, JSON::Any), Hash(String, JSON::Any)}
  class_property cancelled = [] of Int64

  def self.reset : Nil
    @@approvals = {} of Int64 => Bool
    @@resumes = [] of {Hash(String, JSON::Any), Hash(String, JSON::Any)}
    @@cancelled = [] of Int64
  end

  class SubAgent < CrystalLLM::Tool
    parameter :job

    def self.tool_name : String
      "sub_agent"
    end

    def execute(job : String)
      CrystalLLM::Task.new(status: :input_required, status_message: "Waiting for approval to #{job}",
        data: {run_id: 7})
    end

    def resume(task : CrystalLLM::Task, arguments : Hash(String, JSON::Any))
      ChatTasksSpec.resumes << {task.data, arguments}
      ChatTasksSpec.approvals.has_key?(task.data["run_id"].as_i64) ? "Ran #{arguments["job"]}" : task
    end
  end

  class CancellableTask < CrystalLLM::Task
    def cancel : self
      ChatTasksSpec.cancelled << data["run_id"].as_i64
      self
    end
  end

  class Cancellable < SubAgent
    def task(state : Hash(String, JSON::Any), *, tool_call : CrystalLLM::ToolCall? = nil) : CrystalLLM::Task
      CancellableTask.load(state, tool_call: tool_call)
    end
  end

  class StuckTask < CrystalLLM::Task
    def cancel : self
      raise CrystalLLM::Error.new("gone")
    end
  end

  class Stuck < SubAgent
    def task(state : Hash(String, JSON::Any), *, tool_call : CrystalLLM::ToolCall? = nil) : CrystalLLM::Task
      StuckTask.load(state, tool_call: tool_call)
    end
  end

  class WithoutResume < CrystalLLM::Tool
    parameter :job

    def self.tool_name : String
      "sub_agent"
    end

    def execute(job : String)
      CrystalLLM::Task.new(data: {job: job})
    end
  end

  def self.tool_call_message : CrystalLLM::Message
    ChatSpec.tool_call_message({"call_1", "sub_agent", {"job" => JSON::Any.new("deploy")}})
  end

  def self.stubbed_chat(tool) : CrystalLLM::Chat
    ChatSpec.script(tool_call_message, CrystalLLM::Message.new(role: :assistant, content: "Done"))
    ChatSpec.scripted_chat.with_tools(tool)
  end
end

describe CrystalLLM::Chat do
  before_each { ChatTasksSpec.reset }

  it "pauses a tool call that returns a task, without waiting for it" do
    chat = ChatTasksSpec.stubbed_chat(ChatTasksSpec::SubAgent)

    chat.ask("Deploy")

    chat.waiting?.should be_true
    (chat.waiting? && chat.pending_tasks.any?).should be_true
    chat.complete?.should be_false
    task = chat.pending_tasks.first
    task.input_required?.should be_true
    task.status.should eq("input_required")
    task.status_message.should eq("Waiting for approval to deploy")
    task.data.should eq({"run_id" => JSON::Any.new(7_i64)})
    task.tool_call.not_nil!.name.should eq("sub_agent")
  end

  it "resumes the call with its task and arguments every time it completes, until it has a result" do
    chat = ChatTasksSpec.stubbed_chat(ChatTasksSpec::SubAgent)
    chat.ask("Deploy")

    chat.complete
    (chat.waiting? && chat.pending_tasks.any?).should be_true

    ChatTasksSpec.approvals[7_i64] = true
    chat.complete.not_nil!.content.should eq("Done")
    (chat.waiting? && chat.pending_tasks.any?).should be_false
    chat.messages.find!(&.tool_result?).content.should eq("Ran deploy")
    resume = { {"run_id" => JSON::Any.new(7_i64)}, {"job" => JSON::Any.new("deploy")} }
    ChatTasksSpec.resumes.should eq([resume, resume])
  end

  it "rebuilds the task with the tool and cancels it when the chat is cancelled" do
    chat = ChatTasksSpec.stubbed_chat(ChatTasksSpec::Cancellable)
    chat.ask("Deploy")

    chat.pending_tasks.first.should be_a(ChatTasksSpec::CancellableTask)
    chat.cancel
    expect_raises(CrystalLLM::CancelledError) { chat.complete }

    ChatTasksSpec.cancelled.should eq([7_i64])
    chat.waiting?.should be_false
  end

  it "clears a call whose task fails to cancel, and logs its tool call" do
    chat = ChatTasksSpec.stubbed_chat(ChatTasksSpec::Stuck)
    chat.ask("Deploy")
    tool_call_id = chat.messages.find!(&.tool_call?).tool_calls.each_key.first
    log = capture_log do
      chat.cancel
      expect_raises(CrystalLLM::CancelledError) { chat.complete }
    end

    chat.waiting?.should be_false
    log.should contain("CrystalLLM could not cancel the task of tool call #{tool_call_id}: gone")
  end

  it "raises for a tool that returns a task without implementing resume" do
    chat = ChatTasksSpec.stubbed_chat(ChatTasksSpec::WithoutResume)
    chat.ask("Deploy")

    expect_raises(NotImplementedError, /must implement #resume/) { chat.complete }
  end
end
