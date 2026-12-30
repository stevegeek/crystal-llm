# ported from spec/ruby_llm/chat_context_budget_spec.rb @ ruby_llm 2.3.0
# ruby_llm stubs the model's context window and `provider.complete`; here
# the chat runs on a scripted model whose registry entry has the window
# (or none), and the scripted provider records what it is sent.
# The agents declare that model, where ruby_llm's run on the default one,
# and their `window` input is typed (`Int32?`), since a nil JSON::Any input
# would be truthy.
# Not ported:
# - "takes options or a block, not both": a compile error in Crystal.
# - "rejects fields it cannot change": `Message#with` takes typed keywords,
#   so an unknown field does not compile.

require "./spec_helper"
require "./support/chat_helpers"

module ChatContextBudgetSpec
  class Fetch < CrystalLLM::Tool
    @content : String | JSON::Any

    def initialize(@content, @name : String = "fetch", @description : String? = nil)
    end

    def name : String
      @name
    end

    def description : String?
      @description
    end

    def execute
      @content
    end
  end

  def self.tool_returning(name : String, content : String, description : String? = nil) : Fetch
    Fetch.new(content, name, description)
  end

  def self.tool_returning(name : String, content : NamedTuple) : Fetch
    Fetch.new(JSON.parse(content.to_json), name)
  end

  # Asks a chat whose "fetch" returns *content* and may take a quarter of
  # the window, and returns the result message.
  def self.fetched(content) : CrystalLLM::Message
    current = chat.with_tools(tool_returning("fetch", content)).with_context_budget(per_result: 0.25)
    script_answers(call_message("fetch"), answer)
    current.ask("Fetch")
    current.messages.find!(&.tool_result?)
  end

  # A chat on a scripted model whose context window is *window*.
  def self.chat(window : Int32? = 10_000, context : CrystalLLM::Context? = nil) : CrystalLLM::Chat
    ChatSpec.script
    data = FakeLLM.model("budget-1").to_h.merge({"provider" => JSON::Any.new("scripted")})
    data["context_window"] = JSON::Any.new(window.to_i64) if window
    CrystalLLM.config.model_registry_store = ChatSpec::RegistryStore.new([CrystalLLM::Model.new(data)])
    CrystalLLM::Models.reset!
    context ? context.chat(model: "budget-1") : CrystalLLM.chat(model: "budget-1")
  end

  def self.call_message(name : String, id : String = "call_1") : CrystalLLM::Message
    CrystalLLM::Message.new(role: :assistant, content: "",
      tool_calls: [CrystalLLM::ToolCall.new(id: id, name: name, arguments: {} of String => JSON::Any)])
  end

  def self.answer : CrystalLLM::Message
    CrystalLLM::Message.new(role: :assistant, content: "done", input_tokens: 1, output_tokens: 1)
  end

  # Answers every request with `answer`, and returns what each was sent.
  def self.sent_messages : Array(ChatSpec::Call)
    ChatSpec.script(Array.new(100) { answer.as(ChatSpec::Reply) })
  end

  def self.script_answers(*replies : CrystalLLM::Message) : Array(ChatSpec::Call)
    ChatSpec.script(replies.to_a.map(&.as(ChatSpec::Reply)))
  end

  def self.add_round(chat : CrystalLLM::Chat, index : Int32, size : Int32) : Nil
    id = "call_#{index}"
    chat.add_message(role: :user, content: "Round #{index}")
    chat.add_message(call_message("fetch", id))
    chat.add_message(role: :tool, content: "x" * size, tool_call_id: id)
  end

  def self.add_wide_round(chat : CrystalLLM::Chat, *sizes : Int32) : Nil
    calls = sizes.map_with_index do |_, index|
      CrystalLLM::ToolCall.new(id: "wide_#{index}", name: "fetch", arguments: {} of String => JSON::Any)
    end
    chat.add_message(role: :user, content: "Fetch them all")
    chat.add_message(CrystalLLM::Message.new(role: :assistant, content: "", tool_calls: calls.to_a))
    sizes.each_with_index do |size, index|
      chat.add_message(role: :tool, content: "x" * size, tool_call_id: "wide_#{index}")
    end
  end

  # Answers every request, refusing one that would overflow *window*, and
  # returns what each was sent.
  def self.rejecting_overflow(window : Int32 = 10_000) : Array(ChatSpec::Call)
    reply = Proc(ChatSpec::Call, CrystalLLM::Message).new do |call|
      size = call.messages.sum { |message| message.content.to_s.size }
      raise CrystalLLM::ContextLengthExceededError.new("prompt is too long") if size > window * 2

      answer
    end
    ChatSpec.script(Array.new(100) { reply.as(ChatSpec::Reply) })
  end

  def self.budget(**shares) : Hash(String, JSON::Any)
    CrystalLLM::Support::JSONValue.object(**shares)
  end

  def self.results(messages : Array(CrystalLLM::Message)) : Array(CrystalLLM::Message)
    messages.select(&.tool_result?)
  end

  def self.context_warnings(log : String) : Array(String)
    log.lines.select(&.includes?("context budget"))
  end

  class PlainAgent < CrystalLLM::Agent
    model "budget-1"
  end

  class WindowAgent < CrystalLLM::Agent
    model "budget-1"
    context_budget window: 10_000, per_request: 0.7
  end

  class BlockAgent < CrystalLLM::Agent
    model "budget-1"
    inputs window : Int32?
    context_budget { {window: window, per_request: 0.7} if window }
  end

  class BlockChildAgent < BlockAgent
  end

  class SeeingAgent < CrystalLLM::Agent
    model "budget-1"
    class_property seen : String?
    context_budget do
      SeeingAgent.seen = chat.model.id
      {per_request: 0.7}
    end
  end

  class CheckedAgent < CrystalLLM::Agent
    model "budget-1"
    context_budget { {per_request: 2} }
  end

  class OwnBudgetAgent < CrystalLLM::Agent
    model "budget-1"
    context_budget per_request: 0.5
  end

  class NilBudgetAgent < CrystalLLM::Agent
    model "budget-1"
    context_budget nil
  end

  class NilBlockBudgetAgent < CrystalLLM::Agent
    model "budget-1"
    context_budget { nil }
  end
end

describe CrystalLLM::Chat do
  describe "#with_context_budget" do
    it "reads back what was set, and resets with nil" do
      chat = ChatContextBudgetSpec.chat

      chat.with_context_budget(per_result: 0.25, per_request: 0.7).should be(chat)
      chat.context_budget.should eq(ChatContextBudgetSpec.budget(per_result: 0.25, per_request: 0.7))

      chat.with_context_budget(nil)

      chat.context_budget.should be_nil
    end

    it "takes a Hash" do
      chat = ChatContextBudgetSpec.chat
      chat.with_context_budget({per_request: 0.5})

      chat.context_budget.should eq(ChatContextBudgetSpec.budget(per_request: 0.5))
    end

    it "rejects shares outside zero to one and unknown options" do
      chat = ChatContextBudgetSpec.chat

      expect_raises(ArgumentError, /per_result/) { chat.with_context_budget(per_result: 1.5) }
      expect_raises(ArgumentError, /per_request/) { chat.with_context_budget(per_request: 0) }
      expect_raises(ArgumentError, /per_turn/) { chat.with_context_budget(per_turn: 0.5) }
      expect_raises(ArgumentError) { chat.with_context_budget }
    end
  end

  describe "per_result" do
    it "cuts a tool result longer than its share when it is added, with a note for the model" do
      chat = ChatContextBudgetSpec.chat
      chat.with_tools(ChatContextBudgetSpec.tool_returning("fetch", "y" * 100_000)).with_context_budget(per_result: 0.25)
      ChatContextBudgetSpec.script_answers(ChatContextBudgetSpec.call_message("fetch"), ChatContextBudgetSpec.answer)

      chat.ask("Fetch")

      result = chat.messages.find!(&.tool_result?).content.not_nil!
      result.size.should be < 100_000
      result.should start_with("y" * 1_000)
      result.should contain("100000")
      result.should contain("narrower")
    end

    it "cuts the message of a long error and keeps it an error" do
      result = ChatContextBudgetSpec.fetched({error: "z" * 100_000})

      result.content.to_s.size.should be < 100_000
      result.tool_error_message.to_s.should start_with("z" * 1_000)
      result.tool_error_message.to_s.should contain("narrower")
    end

    it "keeps a long error within its share, whatever else the result holds" do
      result = ChatContextBudgetSpec.fetched({error: "failed", rows: "r" * 100_000})

      result.content.to_s.size.should be <= 5_000
      result.tool_error_message.to_s.should start_with("failed\n\n[Result truncated: 6 of 100")
    end

    it "keeps a long error within its share when its message is escaped" do
      result = ChatContextBudgetSpec.fetched({error: "\"" * 100_000})

      result.content.to_s.size.should be <= 5_000
      result.tool_error_message.to_s.should start_with("\"" * 2_000)
      result.tool_error_message.to_s.should contain("narrower")
    end

    it "cuts a long result that is not an error as text" do
      result = ChatContextBudgetSpec.fetched({rows: "r" * 100_000})

      result.content.to_s.should start_with(%({"rows":"rrr))
      result.content.to_s.should contain("narrower")
      result.tool_error_message.should be_nil
    end

    it "leaves a result within its share alone" do
      chat = ChatContextBudgetSpec.chat
      chat.with_tools(ChatContextBudgetSpec.tool_returning("fetch", "short")).with_context_budget(per_result: 0.25)
      ChatContextBudgetSpec.script_answers(ChatContextBudgetSpec.call_message("fetch"), ChatContextBudgetSpec.answer)

      chat.ask("Fetch")

      chat.messages.find!(&.tool_result?).content.should eq("short")
    end

    it "leaves the result a file store already spilled to a file" do
      chat = ChatContextBudgetSpec.chat
      chat.with_tools(ChatContextBudgetSpec.tool_returning("fetch", "y" * 100_000))
        .with_file_store(:memory)
        .with_context_budget(per_result: 0.25)
      ChatContextBudgetSpec.script_answers(ChatContextBudgetSpec.call_message("fetch"), ChatContextBudgetSpec.answer)

      chat.ask("Fetch")

      result = chat.messages.find!(&.tool_result?).content.not_nil!
      result.should contain("read_file")
      result.should_not contain("narrower")
    end

    it "leaves the result of a tool search whole, so the tools it found load" do
      tools = Array.new(10) do |index|
        ChatContextBudgetSpec.tool_returning("invoices_#{index}", "ok", "Manages invoices. " * 12)
      end
      chat = ChatContextBudgetSpec.chat.with_tools(tools, defer: true).with_context_budget(window: 8192, per_result: 0.1)
      search = CrystalLLM::ToolCall.new(id: "call_1", name: "tool_search",
        arguments: {"query" => JSON::Any.new("invoices"), "limit" => JSON::Any.new(10_i64)})
      ChatContextBudgetSpec.script_answers(
        CrystalLLM::Message.new(role: :assistant, content: "", tool_calls: [search]), ChatContextBudgetSpec.answer)

      chat.ask("Find the invoice tools")

      chat.render["tools"].as_a.size.should eq(11)
    end

    it "does nothing without a context window" do
      chat = ChatContextBudgetSpec.chat(nil)
      chat.with_tools(ChatContextBudgetSpec.tool_returning("fetch", "y" * 100_000)).with_context_budget(per_result: 0.25)
      ChatContextBudgetSpec.script_answers(ChatContextBudgetSpec.call_message("fetch"), ChatContextBudgetSpec.answer)

      chat.ask("Fetch")

      chat.messages.find!(&.tool_result?).content.not_nil!.size.should eq(100_000)
    end
  end

  describe "per_request" do
    it "leaves the oldest tool results out of the request, not out of the transcript" do
      chat = ChatContextBudgetSpec.chat
      chat.with_tools(ChatContextBudgetSpec.tool_returning("fetch", "unused")).with_context_budget(per_request: 0.7)
      6.times { |index| ChatContextBudgetSpec.add_round(chat, index, 3_000) }
      sent = ChatContextBudgetSpec.sent_messages

      chat.complete

      results = ChatContextBudgetSpec.results(sent.first.messages)
      results.first.content.not_nil!.should contain("left out")
      results.last.content.should eq("x" * 3_000)
      ChatContextBudgetSpec.results(chat.messages).map(&.content).uniq.should eq(["x" * 3_000])
    end

    it "keeps every call answered, so the request stays well formed" do
      chat = ChatContextBudgetSpec.chat
      chat.with_tools(ChatContextBudgetSpec.tool_returning("fetch", "unused")).with_context_budget(per_request: 0.7)
      6.times { |index| ChatContextBudgetSpec.add_round(chat, index, 3_000) }
      sent = ChatContextBudgetSpec.sent_messages

      chat.complete

      ChatContextBudgetSpec.results(sent.first.messages).map(&.tool_call_id)
        .should eq((0..5).map { |index| "call_#{index}" })
    end

    it "sends everything while the request fits" do
      chat = ChatContextBudgetSpec.chat
      chat.with_tools(ChatContextBudgetSpec.tool_returning("fetch", "unused")).with_context_budget(per_request: 0.7)
      ChatContextBudgetSpec.add_round(chat, 0, 3_000)
      sent = ChatContextBudgetSpec.sent_messages

      chat.complete

      sent.first.messages.find!(&.tool_result?).content.should eq("x" * 3_000)
    end

    it "keeps the results of the latest round while they fit" do
      chat = ChatContextBudgetSpec.chat
      chat.with_tools(ChatContextBudgetSpec.tool_returning("fetch", "unused")).with_context_budget(per_request: 0.7)
      ChatContextBudgetSpec.add_round(chat, 0, 9_000)
      ChatContextBudgetSpec.add_round(chat, 1, 9_000)
      sent = ChatContextBudgetSpec.sent_messages

      chat.complete

      ChatContextBudgetSpec.results(sent.first.messages).first.content.not_nil!.should contain("left out")
      sent.first.messages.reverse.find!(&.tool_result?).content.should eq("x" * 9_000)
    end

    context "when one round alone is over the budget" do
      it "does not leave the chat stuck on every later request" do
        chat = ChatContextBudgetSpec.chat
        chat.with_tools(ChatContextBudgetSpec.tool_returning("fetch", "unused")).with_context_budget(per_request: 0.7)
        ChatContextBudgetSpec.add_wide_round(chat, 9_000, 9_000, 9_000)
        ChatContextBudgetSpec.rejecting_overflow

        chat.complete.not_nil!.content.should eq("done")
        chat.ask("And now?").content.should eq("done")
      end

      it "leaves out the oldest of its results, and keeps those that fit" do
        chat = ChatContextBudgetSpec.chat
        chat.with_tools(ChatContextBudgetSpec.tool_returning("fetch", "unused")).with_context_budget(per_request: 0.7)
        ChatContextBudgetSpec.add_wide_round(chat, 9_000, 9_000, 3_000)
        sent = ChatContextBudgetSpec.rejecting_overflow

        chat.complete

        contents = ChatContextBudgetSpec.results(sent.first.messages).map(&.content.not_nil!)
        contents.first.should contain("left out")
        contents.first.should contain("narrower")
        contents.last(2).should eq(["x" * 9_000, "x" * 3_000])
        ChatContextBudgetSpec.results(chat.messages).map(&.content.not_nil!.size).should eq([9_000, 9_000, 3_000])
      end

      it "leaves out a single result that takes more than the budget, and tells the model" do
        chat = ChatContextBudgetSpec.chat
        chat.with_tools(ChatContextBudgetSpec.tool_returning("fetch", "unused")).with_context_budget(per_request: 0.7)
        ChatContextBudgetSpec.add_wide_round(chat, 30_000)
        sent = ChatContextBudgetSpec.rejecting_overflow

        chat.complete

        content = sent.first.messages.find!(&.tool_result?).content.not_nil!
        content.should contain("left out")
        content.should contain("narrower")
      end

      it "leaves out older rounds first" do
        chat = ChatContextBudgetSpec.chat
        chat.with_tools(ChatContextBudgetSpec.tool_returning("fetch", "unused")).with_context_budget(per_request: 0.7)
        ChatContextBudgetSpec.add_round(chat, 0, 9_000)
        ChatContextBudgetSpec.add_wide_round(chat, 6_000, 6_000)
        sent = ChatContextBudgetSpec.rejecting_overflow

        chat.complete

        contents = ChatContextBudgetSpec.results(sent.first.messages).map(&.content.not_nil!)
        contents.first.should contain("left out")
        contents.last(2).should eq(["x" * 6_000, "x" * 6_000])
      end
    end

    it "moves the cut in steps, so the same prefix goes out for many rounds" do
      chat = ChatContextBudgetSpec.chat(128_000)
      chat.with_tools(ChatContextBudgetSpec.tool_returning("fetch", "unused")).with_context_budget(per_request: 0.7)
      60.times { |index| ChatContextBudgetSpec.add_round(chat, index, 3_000) }
      sent = ChatContextBudgetSpec.sent_messages
      cuts = Array.new(12) do |index|
        ChatContextBudgetSpec.add_round(chat, 60 + index, 3_000)
        chat.complete
        sent.last.messages.count { |message| message.tool_result? && message.content.not_nil!.includes?("left out") }
      end

      cuts.uniq.size.should be >= 2
      cuts.uniq.size.should be <= 3
      cuts.should eq(cuts.sort)
    end

    it "sends the same request prefix for the same messages, between steps" do
      chat = ChatContextBudgetSpec.chat
      chat.with_tools(ChatContextBudgetSpec.tool_returning("fetch", "unused")).with_context_budget(per_request: 0.7)
      sent = ChatContextBudgetSpec.sent_messages
      9.times { |index| ChatContextBudgetSpec.add_round(chat, index, 3_000) }
      chat.complete
      first = sent.last.messages.map(&.content)
      chat.add_message(role: :user, content: "And?")
      chat.complete
      second = sent.last.messages.map(&.content)

      second.first(first.size).should eq(first)
    end
  end

  describe "window:" do
    it "reads back with the shares, and resets with nil" do
      chat = ChatContextBudgetSpec.chat(nil)
      chat.with_context_budget(window: 10_000, per_request: 0.7)

      chat.context_budget.should eq(ChatContextBudgetSpec.budget(window: 10_000, per_request: 0.7))
      chat.with_context_budget(nil).context_budget.should be_nil
    end

    it "gives the shares a window for a model the registry does not know" do
      chat = ChatContextBudgetSpec.chat(nil)
      chat.with_tools(ChatContextBudgetSpec.tool_returning("fetch", "y" * 100_000))
        .with_context_budget(window: 10_000, per_result: 0.25)
      ChatContextBudgetSpec.script_answers(ChatContextBudgetSpec.call_message("fetch"), ChatContextBudgetSpec.answer)

      chat.ask("Fetch")

      chat.messages.find!(&.tool_result?).content.not_nil!.size.should be < 100_000
    end

    it "leaves results out of a request by that window" do
      chat = ChatContextBudgetSpec.chat(nil)
      chat.with_context_budget(window: 10_000, per_request: 0.7)
      6.times { |index| ChatContextBudgetSpec.add_round(chat, index, 3_000) }
      sent = ChatContextBudgetSpec.sent_messages

      chat.complete

      sent.first.messages.find!(&.tool_result?).content.not_nil!.should contain("left out")
    end

    it "wins over the window the registry knows" do
      chat = ChatContextBudgetSpec.chat(1_000_000)
      chat.with_context_budget(window: 10_000, per_request: 0.7)
      6.times { |index| ChatContextBudgetSpec.add_round(chat, index, 3_000) }
      sent = ChatContextBudgetSpec.sent_messages

      chat.complete

      sent.first.messages.find!(&.tool_result?).content.not_nil!.should contain("left out")
    end

    it "rejects anything but a positive whole number" do
      chat = ChatContextBudgetSpec.chat(nil)

      {0, -1, 1.5, "128000"}.each do |window|
        expect_raises(ArgumentError, /window/) { chat.with_context_budget(window: window, per_request: 0.7) }
      end
    end

    it "needs a share to apply it to" do
      chat = ChatContextBudgetSpec.chat(nil)

      expect_raises(ArgumentError, /per_result/) { chat.with_context_budget(window: 10_000) }
    end

    it "is taken by the Agent macro" do
      ChatContextBudgetSpec.chat(nil)

      ChatContextBudgetSpec::WindowAgent.chat.context_budget
        .should eq(ChatContextBudgetSpec.budget(window: 10_000, per_request: 0.7))
    end
  end

  describe "the Agent macro with a block" do
    it "evaluates it for each chat, with the inputs in scope" do
      ChatContextBudgetSpec.chat

      ChatContextBudgetSpec::BlockAgent.chat(window: 10_000).context_budget
        .should eq(ChatContextBudgetSpec.budget(window: 10_000, per_request: 0.7))
      ChatContextBudgetSpec::BlockAgent.new(window: 20_000).chat.context_budget
        .should eq(ChatContextBudgetSpec.budget(window: 20_000, per_request: 0.7))
    end

    it "sets no budget when the block returns nil" do
      ChatContextBudgetSpec.chat

      ChatContextBudgetSpec::BlockAgent.chat(window: nil).context_budget.should be_nil
    end

    it "clears the budget of an existing chat when the block returns nil" do
      existing = ChatContextBudgetSpec.chat.with_context_budget(per_request: 0.5)

      ChatContextBudgetSpec::BlockAgent.new(chat: existing, window: nil).chat.context_budget.should be_nil
    end

    it "leaves the budget of an existing chat alone when the agent declares none" do
      existing = ChatContextBudgetSpec.chat.with_context_budget(per_request: 0.5)

      ChatContextBudgetSpec::PlainAgent.new(chat: existing).chat.context_budget
        .should eq(ChatContextBudgetSpec.budget(per_request: 0.5))
    end

    it "sees the chat, so it can read the model the agent ended up on" do
      ChatContextBudgetSpec.chat
      agent = ChatContextBudgetSpec::SeeingAgent

      agent.chat.context_budget.should eq(ChatContextBudgetSpec.budget(per_request: 0.7))
      agent.seen.should eq(agent.chat.model.id)
    end

    it "is inherited by subclasses" do
      ChatContextBudgetSpec.chat

      ChatContextBudgetSpec::BlockChildAgent.chat(window: 10_000).context_budget
        .should eq(ChatContextBudgetSpec.budget(window: 10_000, per_request: 0.7))
    end

    it "checks what the block returns" do
      ChatContextBudgetSpec.chat

      expect_raises(ArgumentError, /per_request/) { ChatContextBudgetSpec::CheckedAgent.chat }
    end
  end

  describe "a budget without a known window" do
    it "warns once, naming the model and the option" do
      chat = ChatContextBudgetSpec.chat(nil)
      log = capture_log do
        chat.with_context_budget(per_request: 0.7)
        2.times { |index| ChatContextBudgetSpec.add_round(chat, index, 10) }
        ChatContextBudgetSpec.sent_messages

        2.times { chat.complete }
      end

      warnings = ChatContextBudgetSpec.context_warnings(log)
      warnings.size.should eq(1)
      warnings.first.should contain(chat.model.id)
      warnings.first.should contain("window:")
    end

    it "warns when a result is added, before any request" do
      chat = ChatContextBudgetSpec.chat(nil)
      log = capture_log do
        chat.with_tools(ChatContextBudgetSpec.tool_returning("fetch", "y" * 100)).with_context_budget(per_result: 0.25)
        ChatContextBudgetSpec.script_answers(ChatContextBudgetSpec.call_message("fetch"), ChatContextBudgetSpec.answer)

        chat.ask("Fetch")
      end

      ChatContextBudgetSpec.context_warnings(log).size.should eq(1)
    end

    it "says nothing when a window is given or known" do
      chat = ChatContextBudgetSpec.chat(nil)
      log = capture_log do
        chat.with_context_budget(window: 10_000, per_request: 0.7)
        ChatContextBudgetSpec.add_round(chat, 0, 10)
        ChatContextBudgetSpec.sent_messages

        chat.complete
      end

      ChatContextBudgetSpec.context_warnings(log).should be_empty
    end

    it "says nothing without a budget" do
      chat = ChatContextBudgetSpec.chat(nil)
      log = capture_log do
        ChatContextBudgetSpec.add_round(chat, 0, 10)
        ChatContextBudgetSpec.sent_messages

        chat.complete
      end

      ChatContextBudgetSpec.context_warnings(log).should be_empty
    end
  end

  describe "Configuration#context_budget" do
    configured = ChatContextBudgetSpec.budget(per_result: 0.25, per_request: 0.7)

    it "applies to a plain chat" do
      CrystalLLM.config.context_budget = {per_result: 0.25, per_request: 0.7}
      chat = ChatContextBudgetSpec.chat
      chat.with_tools(ChatContextBudgetSpec.tool_returning("fetch", "y" * 100_000))
      ChatContextBudgetSpec.script_answers(ChatContextBudgetSpec.call_message("fetch"), ChatContextBudgetSpec.answer)

      chat.ask("Fetch")

      chat.context_budget.should eq(configured)
      chat.messages.find!(&.tool_result?).content.not_nil!.size.should be < 100_000
    end

    it "applies to an agent" do
      CrystalLLM.config.context_budget = {per_result: 0.25, per_request: 0.7}
      ChatContextBudgetSpec.chat

      ChatContextBudgetSpec::PlainAgent.chat.context_budget.should eq(configured)
    end

    it "gives way to a chat's own budget" do
      CrystalLLM.config.context_budget = {per_result: 0.25, per_request: 0.7}
      chat = ChatContextBudgetSpec.chat

      chat.with_context_budget(per_request: 0.5).context_budget
        .should eq(ChatContextBudgetSpec.budget(per_request: 0.5))
    end

    it "gives way to an agent's own budget" do
      CrystalLLM.config.context_budget = {per_result: 0.25, per_request: 0.7}
      ChatContextBudgetSpec.chat

      ChatContextBudgetSpec::OwnBudgetAgent.chat.context_budget
        .should eq(ChatContextBudgetSpec.budget(per_request: 0.5))
    end

    it "turns off for a chat given nil" do
      CrystalLLM.config.context_budget = {per_result: 0.25, per_request: 0.7}
      chat = ChatContextBudgetSpec.chat
      chat.with_tools(ChatContextBudgetSpec.tool_returning("fetch", "y" * 100_000)).with_context_budget(nil)
      ChatContextBudgetSpec.script_answers(ChatContextBudgetSpec.call_message("fetch"), ChatContextBudgetSpec.answer)

      chat.ask("Fetch")

      chat.context_budget.should be_nil
      chat.messages.find!(&.tool_result?).content.not_nil!.size.should eq(100_000)
    end

    it "turns off for an agent given nil" do
      CrystalLLM.config.context_budget = {per_result: 0.25, per_request: 0.7}
      ChatContextBudgetSpec.chat

      ChatContextBudgetSpec::NilBudgetAgent.chat.context_budget.should be_nil
      ChatContextBudgetSpec::NilBlockBudgetAgent.chat.context_budget.should be_nil
    end

    it "turns off for an existing chat an agent given nil takes" do
      CrystalLLM.config.context_budget = {per_result: 0.25, per_request: 0.7}
      chat = ChatContextBudgetSpec.chat

      ChatContextBudgetSpec::NilBudgetAgent.new(chat: chat).chat.context_budget.should be_nil
    end

    it "keeps to a context's own setting" do
      CrystalLLM.config.context_budget = {per_result: 0.25, per_request: 0.7}
      ChatContextBudgetSpec.chat
      context = CrystalLLM.context { |config| config.context_budget = {per_request: 0.5} }

      context.chat(model: "budget-1").context_budget.should eq(ChatContextBudgetSpec.budget(per_request: 0.5))
      CrystalLLM::Chat.new(model: "budget-1").context_budget.should eq(configured)
      CrystalLLM.config.context_budget.should eq(configured)
    end

    it "takes the new context's setting when a chat moves to it" do
      CrystalLLM.config.context_budget = {per_result: 0.25, per_request: 0.7}
      chat = ChatContextBudgetSpec.chat
      context = CrystalLLM.context { |config| config.context_budget = nil }

      chat.with_context(context).context_budget.should be_nil
      chat.with_context(nil).context_budget.should eq(configured)
    end

    it "keeps a chat's own budget when it moves to another context" do
      CrystalLLM.config.context_budget = {per_result: 0.25, per_request: 0.7}
      chat = ChatContextBudgetSpec.chat
      context = CrystalLLM.context { |config| config.context_budget = {per_request: 0.5} }

      chat.with_context_budget(nil).with_context(context).context_budget.should be_nil
      chat.with_context_budget(per_result: 0.1).with_context(nil).context_budget
        .should eq(ChatContextBudgetSpec.budget(per_result: 0.1))
    end

    it "checks the setting like with_context_budget" do
      expect_raises(ArgumentError, /per_result/) { CrystalLLM.config.context_budget = {per_result: 1.5} }
      expect_raises(ArgumentError, /per_turn/) { CrystalLLM.config.context_budget = {per_turn: 0.5} }
      expect_raises(ArgumentError, /per_result/) { CrystalLLM.config.context_budget = {window: 10_000} }

      CrystalLLM.config.context_budget = {"window" => 10_000, "per_request" => 0.7}

      CrystalLLM.config.context_budget.should eq(ChatContextBudgetSpec.budget(window: 10_000, per_request: 0.7))
    end

    context "when left unset" do
      it "gives chats and agents no budget" do
        ChatContextBudgetSpec.chat.context_budget.should be_nil
        ChatContextBudgetSpec::PlainAgent.chat.context_budget.should be_nil
      end
    end
  end

  describe "Message#with" do
    it "returns a copy with changed fields, leaving the original alone" do
      message = CrystalLLM::Message.new(role: :tool, content: "long", tool_call_id: "call_1")

      copy = message.with(content: "short")

      copy.content.should eq("short")
      copy.tool_call_id.should eq("call_1")
      message.content.should eq("long")
    end

    it "parses the new content" do
      message = CrystalLLM::Message.new(role: :assistant, content: %({"a":1}))
      message.parsed

      message.with(content: %({"a":2})).parsed.should eq(JSON.parse(%({"a": 2})))
    end

    it "drops what the provider would replay with the old text" do
      citation = CrystalLLM::Citation.new(url: "https://example.com", cited_text: "secret")
      message = CrystalLLM::Message.new(role: :assistant, content: "secret",
        raw_content: JSON.parse(%([{"text": "secret"}])), thinking: "mine", thinking_signature: "sig",
        citations: [citation], raw: CrystalLLM::Transport::Response.new(status: 200, body: "secret"))

      copy = message.with(content: "redacted")

      copy.raw_content.should be_nil
      copy.thinking.should be_nil
      copy.citations.should be_empty
      copy.raw.should be_nil
      copy.to_h.to_s.should_not contain("secret")
      message.raw_content.should eq(JSON.parse(%([{"text": "secret"}])))
    end

    it "drops the MCP result that holds the old text of a tool result" do
      mcp_result = CrystalLLM::MCP::Result.new(JSON.parse(%({"content": [{"type": "text", "text": "secret"}]})).as_h)
      message = CrystalLLM::Message.new(role: :tool, content: "secret", tool_call_id: "call_1", mcp_result: mcp_result)

      copy = message.with(content: "redacted")

      copy.mcp_result.should be_nil
      copy.to_h.to_s.should_not contain("secret")
      message.mcp_result.should eq(mcp_result)
    end
  end
end
