# ported from spec/ruby_llm/chat_callbacks_spec.rb @ ruby_llm 2.3.0. ruby_llm
# stubs `provider.complete`; these examples script the provider instead.
# Crystal runs concurrent tools in fibers only, so "keeps progress with its
# own tool call when tools run with threads" is the fibers example alone,
# and "passes reports from threads the tool starts" spawns a fiber that
# carries the tool's fiber storage across, as Crystal requires.

require "./spec_helper"
require "./support/chat_helpers"

module ChatCallbacksSpec
  class CallbackProbe < CrystalLLM::Tool
    description "Returns a callback probe result"

    def self.tool_name : String
      "callback_probe"
    end

    def execute
      "tool result"
    end
  end

  class ProgressProbe < CrystalLLM::Tool
    description "Reports progress while it works"

    def self.tool_name : String
      "progress_probe"
    end

    def execute(label : String)
      progress "Starting #{label}"
      sleep 10.milliseconds
      progress "Finishing #{label}", value: 2, total: 2
      "#{label} done"
    end
  end

  class FanOut < CrystalLLM::Tool
    def self.tool_name : String
      "fan_out"
    end

    def execute
      done = Channel(Nil).new
      snapshot = CrystalLLM::Support::FiberStorage.snapshot
      spawn do
        CrystalLLM::Support::FiberStorage.inherit(snapshot) { progress "Reading in the background" }
        done.send(nil)
      end
      done.receive
      "done"
    end
  end

  def self.progress_calls(*labels : String) : CrystalLLM::Message
    tool_calls = labels.map do |label|
      CrystalLLM::ToolCall.new(id: "call_#{label}", name: "progress_probe",
        arguments: {"label" => JSON::Any.new(label)})
    end
    CrystalLLM::Message.new(role: :assistant, content: nil, tool_calls: tool_calls.to_a)
  end

  def self.complete_message : CrystalLLM::Message
    CrystalLLM::Message.new(role: :assistant, content: "complete")
  end

  def self.progress_chat : CrystalLLM::Chat
    ChatSpec.scripted_chat.with_tools(ProgressProbe)
  end
end

describe CrystalLLM::Chat do
  it "runs additive message callbacks in order" do
    calls = [] of String
    ChatSpec.script(CrystalLLM::Message.new(role: :assistant, content: "done"))
    chat = ChatSpec.scripted_chat

    chat.before_message { calls << "before_one" }
      .before_message { calls << "before_two" }
      .after_message { |message| calls << "after_one #{message.content}" }
      .after_message { |message| calls << "after_two #{message.content}" }

    chat.ask("Hello")

    calls.should eq(["before_one", "before_two", "after_one done", "after_two done"])
  end

  it "runs additive tool callbacks in order" do
    calls = [] of String
    tool_call = CrystalLLM::ToolCall.new(id: "call_1", name: "callback_probe")
    tool_message = CrystalLLM::Message.new(role: :assistant, content: nil, tool_calls: [tool_call])
    final_message = CrystalLLM::Message.new(role: :assistant, content: "complete")
    ChatSpec.script(tool_message, final_message)
    chat = ChatSpec.scripted_chat.with_tools(ChatCallbacksSpec::CallbackProbe)

    chat.before_tool_call { |call| calls << "before_tool_call #{call.name}" }
      .after_tool_result { |result| calls << "after_tool_result #{result}" }

    chat.ask("Use the tool")

    calls.should eq(["before_tool_call callback_probe", "after_tool_result tool result"])
  end

  describe "tool progress" do
    it "passes each report to after_tool_progress with its tool call, before the result" do
      calls = [] of {String?, String?, Float64?}
      ChatSpec.script(ChatCallbacksSpec.progress_calls("a"), ChatCallbacksSpec.complete_message)
      chat = ChatCallbacksSpec.progress_chat

      chat.after_tool_progress { |call, progress| calls << {call.id, progress.message, progress.fraction} }
        .after_tool_result { |result| calls << {"result", result.to_s, nil} }
      chat.ask("Use the tool")

      id = chat.messages.find!(&.tool_call?).tool_calls.keys.first
      calls.should eq([{id, "Starting a", nil}, {id, "Finishing a", 1.0}, {"result", "a done", nil}])
    end

    it "keeps progress with its own tool call when tools run with fibers" do
      calls = [] of {String?, String?}
      lock = Mutex.new
      ChatSpec.script(ChatCallbacksSpec.progress_calls("a", "b"), ChatCallbacksSpec.complete_message)
      chat = ChatCallbacksSpec.progress_chat
      chat.with_tool_options(concurrency: :fibers)

      chat.after_tool_progress { |call, progress| lock.synchronize { calls << {call.id, progress.message} } }
      chat.ask("Use the tools")

      reports = calls.group_by(&.[0]).transform_values(&.map(&.[1]))
      first, second = chat.messages.find!(&.tool_call?).tool_calls.keys
      reports.should eq({first => ["Starting a", "Finishing a"], second => ["Starting b", "Finishing b"]})
    end

    it "passes reports from threads the tool starts" do
      calls = [] of {String?, String?}
      ChatSpec.script(
        CrystalLLM::Message.new(role: :assistant, content: nil, tool_calls: [
          CrystalLLM::ToolCall.new(id: "call_1", name: "fan_out"),
        ]),
        ChatCallbacksSpec.complete_message)
      chat = ChatCallbacksSpec.progress_chat.with_tools(ChatCallbacksSpec::FanOut)

      chat.after_tool_progress { |call, progress| calls << {call.id, progress.message} }
      chat.ask("Use the tool")

      id = chat.messages.find!(&.tool_call?).tool_calls.keys.first
      calls.should eq([{id, "Reading in the background"}])
    end

    it "runs tools that report progress without a callback" do
      ChatSpec.script(ChatCallbacksSpec.progress_calls("a"), ChatCallbacksSpec.complete_message)
      chat = ChatCallbacksSpec.progress_chat

      chat.ask("Use the tool")

      chat.messages.find!(&.tool_result?).content.should eq("a done")
    end
  end
end
