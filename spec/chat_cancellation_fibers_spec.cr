# ported from spec/ruby_llm/chat_cancellation_fibers_spec.rb @ ruby_llm 2.3.0.
# ruby_llm's tools start a child Fiber or an Async task, which inherit
# the fiber storage, and another thread cancels the chat. Here the tools spawn
# a child fiber that carries the storage across with
# `Support::FiberStorage.snapshot` / `.inherit`, as PORTING.md asks of code
# that spawns fibers, and another fiber cancels the chat.

require "./spec_helper"
require "./support/chat_helpers"

module ChatCancellationFibersSpec
  class_property ready = Channel(Nil).new(1)
  class_property release = Channel(Nil).new(1)
  class_property completed = [] of String
  class_property child : Fiber? = nil

  # Runs the block in a child fiber with the caller's fiber storage, and
  # waits for it, raising what it raised.
  def self.in_child(&work : ->) : Nil
    snapshot = CrystalLLM::Support::FiberStorage.snapshot
    done = Channel(Exception?).new(1)
    @@child = spawn do
      CrystalLLM::Support::FiberStorage.inherit(snapshot) { work.call }
      done.send(nil)
    rescue error : Exception
      done.send(error)
    end
    select
    when error = done.receive
      raise error if error
    when timeout(5.seconds)
      raise "The child fiber did not finish"
    end
  end

  class NestedWait < CrystalLLM::Tool
    description "Waits in a child fiber"

    def name : String
      "nested_wait"
    end

    def execute
      ChatCancellationFibersSpec.in_child do
        ChatCancellationFibersSpec.ready.send(nil)
        ChatCancellationFibersSpec.release.receive
        CrystalLLM::Support::Cancellation.check
        ChatCancellationFibersSpec.completed << "continued"
      end
      "done"
    end
  end

  class AsyncWait < CrystalLLM::Tool
    description "Waits in an async child"

    def name : String
      "async_wait"
    end

    def execute
      ChatCancellationFibersSpec.in_child do
        ChatCancellationFibersSpec.ready.send(nil)
        ChatCancellationFibersSpec.release.receive
        CrystalLLM::Support::Cancellation.check
        ChatCancellationFibersSpec.completed << "continued"
      end
      "done"
    end
  end

  def self.chat(tool, name : String) : CrystalLLM::Chat
    call = CrystalLLM::ToolCall.new(id: "call_wait", name: name)
    ChatSpec.script(CrystalLLM::Message.new(role: :assistant, content: "", tool_calls: [call]))
    ChatSpec.scripted_chat.with_tools(tool)
  end

  def self.cancel_when_ready(chat : CrystalLLM::Chat) : Channel(Nil)
    finished = Channel(Nil).new(1)
    spawn do
      ready.receive
      chat.cancel
      release.send(nil)
      finished.send(nil)
    end
    finished
  end
end

describe CrystalLLM::Chat do
  before_each do
    ChatCancellationFibersSpec.ready = Channel(Nil).new(1)
    ChatCancellationFibersSpec.release = Channel(Nil).new(1)
    ChatCancellationFibersSpec.completed.clear
    ChatCancellationFibersSpec.child = nil
  end

  it "stops a tool child fiber at its checkpoint when another fiber cancels the chat" do
    chat = ChatCancellationFibersSpec.chat(ChatCancellationFibersSpec::NestedWait, "nested_wait")
    canceller = ChatCancellationFibersSpec.cancel_when_ready(chat)

    expect_raises(CrystalLLM::CancelledError) { chat.ask("Wait") }
    canceller.receive
    ChatCancellationFibersSpec.completed.should be_empty
    chat.cancelled?.should be_false
  end

  it "stops a waiting async tool child when another fiber cancels the chat" do
    chat = ChatCancellationFibersSpec.chat(ChatCancellationFibersSpec::AsyncWait, "async_wait")
    canceller = ChatCancellationFibersSpec.cancel_when_ready(chat)

    expect_raises(CrystalLLM::CancelledError) { chat.ask("Wait") }
    canceller.receive
    ChatCancellationFibersSpec.completed.should be_empty
    ChatCancellationFibersSpec.child.try(&.dead?).should be_true
    chat.cancelled?.should be_false
  end
end
