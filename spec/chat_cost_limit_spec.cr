# ported from spec/ruby_llm/chat_cost_limit_spec.rb @ ruby_llm 2.3.0
# ruby_llm stubs `provider.complete` of the chat and of its OpenAI fallback;
# these examples script both ("scripted-1" and "scripted-2"), and
# `compact_when_due` is overridden in a subclass. Not ported: "refuses" for
# Complex, String, and true (`cost:` takes a Number). A chat keeps a
# BigDecimal limit as a Float64.

require "./spec_helper"
require "./support/chat_helpers"

module ChatCostLimitSpec
  class_property counter = 0

  class Lookup < CrystalLLM::Tool
    def self.tool_name : String
      "lookup"
    end

    def execute
      "found"
    end
  end

  class Charge < CrystalLLM::Tool
    requires_approval

    def self.tool_name : String
      "charge"
    end

    def execute
      "charged"
    end
  end

  # Tells when it would compact.
  class Compacting < CrystalLLM::Chat
    getter between_rounds_count = 0
    property between_rounds : Proc(Nil)?

    private def compact_when_due(*, before_answer : Bool = false,
                                 between_rounds : Bool = false) : CrystalLLM::Message | Bool | Nil
      if between_rounds
        @between_rounds_count += 1
        @between_rounds.try(&.call)
      end
      super
    end
  end

  class LimitedAgent < CrystalLLM::Agent
    model "scripted-1"
    tools Lookup
    tool_options cost: 0.15
  end

  def self.tokens : CrystalLLM::Tokens
    CrystalLLM::Tokens.new(input: 1, output: 1)
  end

  # A cost of *total*, or an unknown one.
  def self.cost(total : Float64?) : CrystalLLM::Cost
    total ? CrystalLLM::Cost.from_h({total: total}, tokens: tokens) : CrystalLLM::Cost.new(tokens: tokens)
  end

  def self.calls(name : String = "lookup", *, spent : Float64? = 0.1) : CrystalLLM::Message
    @@counter += 1
    CrystalLLM::Message.new(role: :assistant, content: "", tokens: tokens, cost: cost(spent),
      tool_calls: [CrystalLLM::ToolCall.new(id: "call_#{@@counter}", name: name)])
  end

  def self.answer(*, spent : Float64? = 0.1) : CrystalLLM::Message
    CrystalLLM::Message.new(role: :assistant, content: "done", tokens: tokens, cost: cost(spent))
  end

  def self.chat : CrystalLLM::Chat
    ChatSpec.script
    ChatSpec.scripted_chat.with_tools(Lookup)
  end

  def self.compacting_chat : Compacting
    ChatSpec.script
    Compacting.new(model: "scripted-1").with_tools(Lookup)
  end

  # Scripts a model that never stops calling tools.
  def self.looping(spent : Float64? = 0.1) : Array(ChatSpec::Call)
    ChatSpec.script(Array.new(12) { calls(spent: spent) })
  end

  def self.entry(chat : CrystalLLM::Chat, status : Symbol, total : Float64?) : CrystalLLM::Accounting::Usage::Entry
    CrystalLLM::Accounting::Usage::Entry.new(operation: :chat, provider: "scripted", model: chat.model.id,
      status: status, tokens: tokens, cost: cost(total))
  end

  # A first attempt that fails after the provider billed *total* for it.
  def self.failure(chat : CrystalLLM::Chat, total : Float64?) : Proc(ChatSpec::Call, CrystalLLM::Message)
    Proc(ChatSpec::Call, CrystalLLM::Message).new do |call|
      call.usage_recorder.try(&.call(entry(chat, :failed, total)))
      raise CrystalLLM::RateLimitError.new("busy")
    end
  end

  def self.limited(cost : Number?) : CrystalLLM::Chat
    chat.with_tool_options(cost: cost)
  end

  def self.fallback_requests : Int32
    ChatSpec::Scripted.calls.count(&.model.id.==("scripted-2"))
  end
end

describe CrystalLLM::Chat do
  describe "with_tool_options(cost:)" do
    it "is off by default" do
      ChatCostLimitSpec.chat.tool_options[:cost].should be_nil
    end

    it "keeps the limit beside the other options and returns the chat" do
      chat = ChatCostLimitSpec.chat

      chat.with_tool_options(cost: 0.5, rounds: 25).should be(chat)
      chat.tool_options[:cost].should eq(0.5)
      chat.tool_options[:rounds].should eq(25)
    end

    it "carries over to a copy of the chat" do
      ChatCostLimitSpec.limited(0.5).dup.tool_options[:cost].should eq(0.5)
    end

    it "takes whole dollars and decimals" do
      ChatCostLimitSpec.limited(2).tool_options[:cost].should eq(2)
      ChatCostLimitSpec.limited(BigDecimal.new("0.25")).tool_options[:cost].should eq(BigDecimal.new("0.25"))
    end

    it "resets with nil" do
      chat = ChatCostLimitSpec.limited(0.1).with_tool_options(cost: nil)
      ChatSpec.script(ChatCostLimitSpec.calls, ChatCostLimitSpec.calls, ChatCostLimitSpec.answer)

      chat.ask("Go").content.should eq("done")
      chat.tool_options[:cost].should be_nil
    end

    {0, -1, Float64::INFINITY, Float64::NAN}.each do |value|
      it "refuses #{value.inspect}" do
        expect_raises(ArgumentError,
          "Invalid cost value: #{value.inspect}. Valid values are positive amounts in US dollars") do
          ChatCostLimitSpec.limited(value)
        end
      end
    end

    it "stays out of what the provider receives" do
      chat = ChatCostLimitSpec.limited(1)
      calls = ChatSpec.script(ChatCostLimitSpec.answer)

      chat.ask("Go")

      calls.first.tool_prefs.to_json.should eq(%({"choice":null,"calls":null}))
    end
  end

  describe "the limit" do
    it "stops once the turn has spent it, before the next model call" do
      chat = ChatCostLimitSpec.limited(0.25)
      requests = ChatCostLimitSpec.looping

      expect_raises(CrystalLLM::CostLimitError) { chat.ask("Go") }
      requests.size.should eq(3)
    end

    it "says the limit, the spend, and how to continue" do
      chat = ChatCostLimitSpec.limited(0.25)
      ChatCostLimitSpec.looping

      error = expect_raises(CrystalLLM::CostLimitError) { chat.ask("Go") }
      error.message.should eq("Reached the cost limit ($0.25) after spending $0.3. Every tool call has its result, " \
                              "so call complete to continue, or raise the limit with with_tool_options(cost:).")
    end

    it "stops when the turn spends exactly the limit" do
      chat = ChatCostLimitSpec.limited(0.5)
      requests = ChatCostLimitSpec.looping(0.25)

      expect_raises(CrystalLLM::CostLimitError) { chat.ask("Go") }
      requests.size.should eq(2)
    end

    it "stops when decimal costs add up to exactly the limit" do
      chat = ChatCostLimitSpec.limited(0.07)
      requests = ChatSpec.script(ChatCostLimitSpec.calls(spent: 0.01), ChatCostLimitSpec.calls(spent: 0.06),
        ChatCostLimitSpec.answer)

      expect_raises(CrystalLLM::CostLimitError, /after spending \$0\.07\./) { chat.ask("Go") }
      requests.size.should eq(2)
    end

    it "is not a failed provider request" do
      CrystalLLM::CostLimitError.new.is_a?(CrystalLLM::Error).should be_false
    end

    it "leaves no tool call unanswered" do
      chat = ChatCostLimitSpec.limited(0.15)
      ChatCostLimitSpec.looping

      expect_raises(CrystalLLM::CostLimitError) { chat.ask("Go") }
      chat.messages.map(&.role).should eq(%w[user assistant tool assistant tool])
      chat.waiting?.should be_false
    end

    it "lets the model answer within the limit" do
      chat = ChatCostLimitSpec.limited(0.25)
      ChatSpec.script(ChatCostLimitSpec.calls, ChatCostLimitSpec.answer)

      chat.ask("Go").content.should eq("done")
    end

    it "does not stop a turn whose answer crosses the limit" do
      chat = ChatCostLimitSpec.limited(0.25)
      ChatSpec.script(ChatCostLimitSpec.calls, ChatCostLimitSpec.answer(spent: 1.0))

      chat.ask("Go").content.should eq("done")
    end

    it "counts only the current turn" do
      chat = ChatCostLimitSpec.limited(0.25)
      ChatSpec.script(ChatCostLimitSpec.calls, ChatCostLimitSpec.answer, ChatCostLimitSpec.calls,
        ChatCostLimitSpec.answer)

      chat.ask("First")

      chat.ask("Second").content.should eq("done")
      chat.cost.total.not_nil!.should be_close(0.4, 1e-9)
    end

    it "counts the requests of a steering message that joins the turn" do
      chat = ChatCostLimitSpec.limited(0.25)
      first = Proc(ChatSpec::Call, CrystalLLM::Message).new do |_call|
        chat.queue("Use the EU file")
        ChatCostLimitSpec.answer
      end
      requests = ChatSpec.script(first, ChatCostLimitSpec.calls, ChatCostLimitSpec.calls, ChatCostLimitSpec.answer)

      expect_raises(CrystalLLM::CostLimitError) { chat.ask("Go") }
      requests.size.should eq(3)
    end

    it "counts a summary written between rounds before the next request" do
      chat = ChatCostLimitSpec.compacting_chat.with_tool_options(cost: 0.25)
      requests = ChatCostLimitSpec.looping
      chat.between_rounds = Proc(Nil).new do
        chat.usage_entries << ChatCostLimitSpec.entry(chat, :succeeded, 0.2) if chat.usage_entries.size == 1
      end

      expect_raises(CrystalLLM::CostLimitError) { chat.ask("Go") }
      requests.size.should eq(1)
    end

    it "writes no summary between rounds once the limit is spent" do
      chat = ChatCostLimitSpec.compacting_chat.with_tool_options(cost: 0.15)
      ChatCostLimitSpec.looping

      expect_raises(CrystalLLM::CostLimitError) { chat.ask("Go") }
      chat.between_rounds_count.should eq(2)
    end

    it "counts from zero when a new chat goes on with a turn" do
      chat = ChatCostLimitSpec.chat.with_tool_options(cost: 0.15, rounds: 5)
      chat.add_message(role: :user, content: "Go")
      ChatSpec.script(ChatCostLimitSpec.calls, ChatCostLimitSpec.answer)

      chat.continue_turn(recount: false).not_nil!.content.should eq("done")
    end

    it "counts failed attempts the provider billed" do
      chat = ChatCostLimitSpec.limited(0.15)
      ChatSpec.script(ChatCostLimitSpec.calls, ChatCostLimitSpec.answer)
      chat.before_message do
        chat.usage_entries << ChatCostLimitSpec.entry(chat, :failed, 0.1) if chat.usage_entries.size == 1
      end

      expect_raises(CrystalLLM::CostLimitError) { chat.ask("Go") }
    end

    it "stops before a fallback once a failed attempt spent the limit" do
      chat = ChatCostLimitSpec.limited(0.1).with_fallbacks("scripted-2")
      ChatSpec.script(ChatCostLimitSpec.failure(chat, 0.1), ChatCostLimitSpec.answer)

      error = expect_raises(CrystalLLM::CostLimitError) { chat.ask("Go") }
      error.cause.should be_a(CrystalLLM::RateLimitError)
      ChatCostLimitSpec.fallback_requests.should eq(0)
    end

    it "falls back after a failed attempt within the limit" do
      chat = ChatCostLimitSpec.limited(0.1).with_fallbacks("scripted-2")
      ChatSpec.script(ChatCostLimitSpec.failure(chat, 0.05), ChatCostLimitSpec.answer)

      chat.ask("Go").content.should eq("done")
      ChatCostLimitSpec.fallback_requests.should eq(1)
    end

    it "falls back after a failed attempt with no known cost" do
      chat = ChatCostLimitSpec.limited(0.1).with_fallbacks("scripted-2")
      ChatSpec.script(ChatCostLimitSpec.failure(chat, nil), ChatCostLimitSpec.answer)

      chat.ask("Go").content.should eq("done")
      ChatCostLimitSpec.fallback_requests.should eq(1)
    end

    it "leaves a failed attempt with no known cost out of the turn" do
      chat = ChatCostLimitSpec.limited(0.25).with_fallbacks("scripted-2")
      ChatSpec.script([ChatCostLimitSpec.failure(chat, nil)] + Array.new(6) { ChatCostLimitSpec.calls })

      expect_raises(CrystalLLM::CostLimitError, /after spending \$0\.3\./) { chat.ask("Go") }
      ChatCostLimitSpec.fallback_requests.should eq(3)
    end

    it "counts a failed attempt the provider billed toward a later round" do
      chat = ChatCostLimitSpec.limited(0.25).with_fallbacks("scripted-2")
      ChatSpec.script([ChatCostLimitSpec.failure(chat, 0.05)] + Array.new(6) { ChatCostLimitSpec.calls })

      expect_raises(CrystalLLM::CostLimitError, /after spending \$0\.25\./) { chat.ask("Go") }
      ChatCostLimitSpec.fallback_requests.should eq(2)
    end

    it "falls back without a limit, whatever the failed attempt cost" do
      chat = ChatCostLimitSpec.chat.with_fallbacks("scripted-2")
      ChatSpec.script(ChatCostLimitSpec.failure(chat, nil), ChatCostLimitSpec.answer)

      chat.ask("Go").content.should eq("done")
    end
  end

  describe "an unknown cost" do
    it "stops the turn instead of counting it as free" do
      chat = ChatCostLimitSpec.limited(100)
      requests = ChatCostLimitSpec.looping(nil)

      error = expect_raises(CrystalLLM::CostLimitError) { chat.ask("Go") }
      error.message.should eq("Can't keep the turn within the cost limit ($100): a request's cost is unknown. Give " \
                              "its model a price with config.price, or remove the limit with " \
                              "with_tool_options(cost: nil).")
      requests.size.should eq(1)
    end

    it "does not matter without a limit" do
      chat = ChatCostLimitSpec.chat
      ChatSpec.script(ChatCostLimitSpec.calls(spent: nil), ChatCostLimitSpec.answer(spent: nil))

      chat.ask("Go").content.should eq("done")
    end

    it "does not matter for a turn that asks once" do
      chat = ChatCostLimitSpec.limited(1)
      ChatSpec.script(ChatCostLimitSpec.answer(spent: nil))

      chat.ask("Go").content.should eq("done")
    end
  end

  describe "counting" do
    it "starts again on each complete" do
      chat = ChatCostLimitSpec.limited(0.15)
      requests = ChatCostLimitSpec.looping
      expect_raises(CrystalLLM::CostLimitError) { chat.ask("Go") }

      expect_raises(CrystalLLM::CostLimitError) { chat.complete }
      requests.size.should eq(4)
    end

    it "lets complete keep going to the answer" do
      chat = ChatCostLimitSpec.limited(0.1)
      ChatSpec.script(ChatCostLimitSpec.calls, ChatCostLimitSpec.answer)
      expect_raises(CrystalLLM::CostLimitError) { chat.ask("Go") }

      chat.complete.not_nil!.content.should eq("done")
    end

    it "starts again after a pause for a person" do
      chat = ChatCostLimitSpec.limited(0.25).with_tools(ChatCostLimitSpec::Charge)
      requests = ChatSpec.script(ChatCostLimitSpec.calls("charge"), ChatCostLimitSpec.calls, ChatCostLimitSpec.calls,
        ChatCostLimitSpec.calls, ChatCostLimitSpec.answer)

      chat.ask("Go")
      chat.pending_questions.size.should eq(1)
      chat.pending_questions.first.approve

      expect_raises(CrystalLLM::CostLimitError) { chat.complete }
      requests.size.should eq(4)
    end

    it "does not limit a loop driven with step" do
      chat = ChatCostLimitSpec.limited(0.1)
      ChatCostLimitSpec.looping
      chat.ask_later("Go")

      6.times { chat.step }

      chat.messages.count(&.tool_result?).should eq(3)
    end

    it "does not limit a fallback in a loop driven with step" do
      chat = ChatCostLimitSpec.limited(0.1).with_fallbacks("scripted-2")
      ChatSpec.script(ChatCostLimitSpec.failure(chat, 0.1), ChatCostLimitSpec.answer)
      chat.ask_later("Go")

      chat.step.as(CrystalLLM::Message).content.should eq("done")
      ChatCostLimitSpec.fallback_requests.should eq(1)
    end
  end

  describe "on an agent" do
    it "takes cost through the macro" do
      ChatCostLimitSpec.looping
      agent = ChatCostLimitSpec::LimitedAgent.new

      agent.tool_options[:cost].should eq(0.15)
      expect_raises(CrystalLLM::CostLimitError) { agent.ask("Go") }
    end
  end
end
