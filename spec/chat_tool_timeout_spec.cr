# ported from spec/ruby_llm/chat_tool_timeout_spec.rb @ ruby_llm 2.3.0
# ruby_llm stubs `provider.complete`; these examples script the provider.
# A slow tool checks for its cancellation as it sleeps, since Crystal cannot
# raise in a fiber that is running; one example covers a tool that never
# checks. Crystal runs concurrent tools in fibers only, so the "threads"
# examples are not ported, nor are the ones refusing "10", nil and true
# (compile errors for a `Number | Bool`, except true, which is kept).

require "./spec_helper"
require "./support/chat_helpers"

module ChatToolTimeoutSpec
  # The slow tools that ended, in the running example: a fiber an earlier one
  # left behind still adds to that example's list.
  class_property finished = [] of String

  # Sleeps, stopping when the call is cancelled.
  class Slow < CrystalLLM::Tool
    def self.tool_name : String
      "lookup"
    end

    @finished : Array(String)

    def initialize(@seconds : Float64 = 5.0)
      @finished = ChatToolTimeoutSpec.finished
    end

    def execute
      CrystalLLM::Support::Cancellation.pause(@seconds)
      "found"
    ensure
      @finished << name
    end
  end

  class Other < Slow
    def self.tool_name : String
      "other"
    end
  end

  class Fast < CrystalLLM::Tool
    def self.tool_name : String
      "fast"
    end

    def execute
      "found"
    end
  end

  class Quick < CrystalLLM::Tool
    def self.tool_name : String
      "quick"
    end

    def execute
      "quick"
    end
  end

  class Half < Slow
    timeout 0.5
  end

  class Untimed < Slow
    timeout false
  end

  class Three < Slow
    timeout 3
  end

  class Inheriting < Three
  end

  class Tenth < Slow
    timeout 0.1
  end

  class OneSecond < Slow
    timeout 1
  end

  class FiveSeconds < Slow
    timeout 5
  end

  # Never checks whether its call was cancelled.
  class Deaf < CrystalLLM::Tool
    timeout 0.1

    def self.tool_name : String
      "lookup"
    end

    def execute
      sleep 1.second
      "found"
    end
  end

  class Handling < Slow
    timeout 0.1
    rescue_from(CrystalLLM::ToolTimeoutError) { |error| "Too slow: #{error.message.to_s[0, 13]}" }
  end

  class HandlingAny < Slow
    timeout 0.1
    rescue_from(Exception) { |error| error.class.name }
  end

  class GivingUp < CrystalLLM::Tool
    timeout 0.1

    def self.tool_name : String
      "lookup"
    end

    def execute
      CrystalLLM::Support::Cancellation.pause(5)
      "found"
    rescue error : Exception
      "gave up: #{error.is_a?(CrystalLLM::CancelledError)}"
    end
  end

  class Outer < CrystalLLM::Tool
    timeout 0.2

    def self.tool_name : String
      "outer"
    end

    def initialize(@inner : CrystalLLM::Chat)
    end

    def execute
      @inner.ask("Inner").content
    end
  end

  class Working < CrystalLLM::Tool
    timeout 0.1

    def self.tool_name : String
      "lookup"
    end

    def execute
      CrystalLLM::Task.new(status: :working)
    end

    def resume(task : CrystalLLM::Task, arguments : Hash(String, JSON::Any))
      CrystalLLM::Support::Cancellation.pause(5)
      "found"
    end
  end

  class TimedAgent < CrystalLLM::Agent
    model "scripted-1"
    tools Slow
    tool_options timeout: 0.1
  end

  def self.calls(*names : String) : CrystalLLM::Message
    calls = names.map_with_index { |name, index| {"call_#{index}", name, {} of String => JSON::Any} }
    ChatSpec.tool_call_message(*calls)
  end

  def self.chat : CrystalLLM::Chat
    ChatSpec.script
    ChatSpec.scripted_chat
  end

  def self.run(chat : CrystalLLM::Chat, *names : String) : CrystalLLM::Message
    ChatSpec.script(calls(*names), ChatSpec.answer("done"))
    chat.ask("Go")
  end

  def self.results(chat) : Array(String?)
    chat.messages.select(&.tool_result?).map(&.content)
  end

  def self.timed_out(name : String, seconds : Number) : String
    {error: "The #{name} call ran past its #{seconds}-second timeout and was stopped. " \
            "The call may have partly run, so check before trying it again."}.to_json
  end

  def self.elapsed(&) : Time::Span
    started = Time.instant
    yield
    Time.instant - started
  end
end

describe CrystalLLM::Chat do
  before_each { ChatToolTimeoutSpec.finished = [] of String }

  describe "Tool.timeout" do
    it "is unset by default" do
      ChatToolTimeoutSpec::Slow.timeout.should be_nil
      ChatToolTimeoutSpec::Slow.new.timeout.should be_nil
    end

    it "keeps seconds or false" do
      ChatToolTimeoutSpec::Half.timeout.should eq(0.5)
      ChatToolTimeoutSpec::Untimed.timeout.should eq(false)
    end

    it "is inherited" do
      ChatToolTimeoutSpec::Inheriting.timeout.should eq(3)
    end

    {0, -1, Float64::INFINITY, true}.each do |value|
      it "refuses #{value.inspect}" do
        expect_raises(ArgumentError, "timeout takes a positive number of seconds or false") do
          ChatToolTimeoutSpec::Quick.timeout(value)
        end
      end
    end

    it "stops the call and tells the model" do
      chat = ChatToolTimeoutSpec.chat.with_tools(ChatToolTimeoutSpec::Tenth)

      ChatToolTimeoutSpec.run(chat, "lookup").content.should eq("done")
      ChatToolTimeoutSpec.results(chat).should eq([ChatToolTimeoutSpec.timed_out("lookup", 0.1)])
    end

    it "goes on without a call that never checks for its cancellation" do
      chat = ChatToolTimeoutSpec.chat.with_tools(ChatToolTimeoutSpec::Deaf)

      ChatToolTimeoutSpec.elapsed { ChatToolTimeoutSpec.run(chat, "lookup") }.should be < 0.9.seconds
      ChatToolTimeoutSpec.results(chat).should eq([ChatToolTimeoutSpec.timed_out("lookup", 0.1)])
    end

    it "runs the tool to its end when it finishes in time" do
      chat = ChatToolTimeoutSpec.chat.with_tools(ChatToolTimeoutSpec::FiveSeconds.new(0.0))

      ChatToolTimeoutSpec.run(chat, "lookup")

      ChatToolTimeoutSpec.results(chat).should eq(["found"])
    end

    it "runs the tool ensure blocks" do
      chat = ChatToolTimeoutSpec.chat.with_tools(ChatToolTimeoutSpec::Tenth)

      ChatToolTimeoutSpec.run(chat, "lookup")

      ChatToolTimeoutSpec.finished.should eq(["lookup"])
    end

    it "takes the result of a rescue_from handler for ToolTimeoutError" do
      chat = ChatToolTimeoutSpec.chat.with_tools(ChatToolTimeoutSpec::Handling)

      ChatToolTimeoutSpec.run(chat, "lookup")

      ChatToolTimeoutSpec.results(chat).should eq(["Too slow: The lookup ca"])
    end

    it "reaches a handler for Exception" do
      chat = ChatToolTimeoutSpec.chat.with_tools(ChatToolTimeoutSpec::HandlingAny)

      ChatToolTimeoutSpec.run(chat, "lookup")

      ChatToolTimeoutSpec.results(chat).should eq(["CrystalLLM::ToolTimeoutError"])
    end

    it "lets the tool's own rescue answer, as for a cancelled chat" do
      chat = ChatToolTimeoutSpec.chat.with_tools(ChatToolTimeoutSpec::GivingUp)

      ChatToolTimeoutSpec.run(chat, "lookup")

      ChatToolTimeoutSpec.results(chat).should eq(["gave up: true"])
    end
  end

  describe "a call nested in a timed call" do
    it "lets the outer call's expiry through the inner call's timeout" do
      inner = ChatToolTimeoutSpec.chat.with_tools(ChatToolTimeoutSpec::FiveSeconds)
      chat = ChatSpec.scripted_chat.with_tools(ChatToolTimeoutSpec::Outer.new(inner))
      ChatSpec.script(ChatToolTimeoutSpec.calls("outer"), ChatToolTimeoutSpec.calls("lookup"), ChatSpec.answer("done"))

      ChatToolTimeoutSpec.elapsed { chat.ask("Go") }.should be < 2.seconds

      ChatToolTimeoutSpec.results(chat).should eq([ChatToolTimeoutSpec.timed_out("outer", 0.2)])
    end

    it "stops the fibers the inner chat runs its tools on" do
      inner = ChatToolTimeoutSpec.chat.with_tools(ChatToolTimeoutSpec::Slow, ChatToolTimeoutSpec::Other)
        .with_tool_options(concurrency: :fibers)
      chat = ChatSpec.scripted_chat.with_tools(ChatToolTimeoutSpec::Outer.new(inner))
      ChatSpec.script(ChatToolTimeoutSpec.calls("outer"), ChatToolTimeoutSpec.calls("lookup", "other"),
        ChatSpec.answer("done"))

      ChatToolTimeoutSpec.elapsed { chat.ask("Go") }.should be < 2.seconds

      ChatToolTimeoutSpec.results(chat).should eq([ChatToolTimeoutSpec.timed_out("outer", 0.2)])
      ChatToolTimeoutSpec.finished.sort.should eq(%w[lookup other])
    end
  end

  it "times out a tool's own task when resuming it runs too long" do
    chat = ChatToolTimeoutSpec.chat.with_tools(ChatToolTimeoutSpec::Working)
    ChatToolTimeoutSpec.run(chat, "lookup")

    ChatToolTimeoutSpec.elapsed { chat.complete }.should be < 2.seconds

    ChatToolTimeoutSpec.results(chat).should eq([ChatToolTimeoutSpec.timed_out("lookup", 0.1)])
  end

  describe "with_tool_options(timeout:)" do
    it "is off by default and keeps the timeout beside the other options" do
      chat = ChatToolTimeoutSpec.chat

      chat.tool_options[:timeout].should be_nil
      chat.with_tool_options(timeout: 30, rounds: 5).should be(chat)
      chat.tool_options[:timeout].should eq(30)
      chat.tool_options[:rounds].should eq(5)
    end

    it "resets with nil" do
      ChatToolTimeoutSpec.chat.with_tool_options(timeout: 30).with_tool_options(timeout: nil)
        .tool_options[:timeout].should be_nil
    end

    {0, -2, Float64::NAN}.each do |value|
      it "refuses #{value.inspect}" do
        expect_raises(ArgumentError,
          "Invalid timeout value: #{value.inspect}. Valid values are positive numbers of seconds") do
          ChatToolTimeoutSpec.chat.with_tool_options(timeout: value)
        end
      end
    end

    it "times out tools without their own timeout" do
      chat = ChatToolTimeoutSpec.chat.with_tools(ChatToolTimeoutSpec::Slow, ChatToolTimeoutSpec::Quick)
        .with_tool_options(timeout: 0.1)

      ChatToolTimeoutSpec.run(chat, "lookup", "quick")

      ChatToolTimeoutSpec.results(chat).should eq([ChatToolTimeoutSpec.timed_out("lookup", 0.1), "quick"])
    end

    it "gives way to the tool's own timeout" do
      chat = ChatToolTimeoutSpec.chat.with_tools(ChatToolTimeoutSpec::OneSecond.new(0.3)).with_tool_options(timeout: 0.1)

      ChatToolTimeoutSpec.run(chat, "lookup")

      ChatToolTimeoutSpec.results(chat).should eq(["found"])
    end

    it "leaves a tool with timeout false alone" do
      chat = ChatToolTimeoutSpec.chat.with_tools(ChatToolTimeoutSpec::Untimed.new(0.3)).with_tool_options(timeout: 0.1)

      ChatToolTimeoutSpec.run(chat, "lookup")

      ChatToolTimeoutSpec.results(chat).should eq(["found"])
    end

    it "times out each call on its own fiber" do
      chat = ChatToolTimeoutSpec.chat.with_tools(ChatToolTimeoutSpec::Slow, ChatToolTimeoutSpec::Fast)
        .with_tool_options(timeout: 0.2, concurrency: :fibers)

      ChatToolTimeoutSpec.elapsed { ChatToolTimeoutSpec.run(chat, "lookup", "fast") }.should be < 2.seconds

      ChatToolTimeoutSpec.results(chat).compact.sort.should eq(
        [ChatToolTimeoutSpec.timed_out("lookup", 0.2), "found"].sort)
    end

    it "takes timeout through the agent macro" do
      ChatSpec.script(ChatToolTimeoutSpec.calls("lookup"), ChatSpec.answer("done"))
      agent = ChatToolTimeoutSpec::TimedAgent.new

      agent.ask("Go")

      ChatToolTimeoutSpec.results(agent).should eq([ChatToolTimeoutSpec.timed_out("lookup", 0.1)])
    end
  end
end
