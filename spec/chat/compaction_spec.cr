# ported from spec/ruby_llm/chat/compaction_spec.rb @ ruby_llm 2.3.0

require "../spec_helper"
require "../support/chat_helpers"

module CompactionSpec
  alias Compaction = CrystalLLM::Chat::Compaction

  def self.message(role : Symbol, content : String? = nil, **options) : CrystalLLM::Message
    CrystalLLM::Message.new(**options, role: role, content: content || "#{role} text")
  end

  def self.marked(content : String, marks) : CrystalLLM::Message
    message(:assistant, content,
      raw_content: JSON.parse({CrystalLLM::Message::COMPACTION => marks}.to_json))
  end

  def self.summary(kept : Int32, left_out : Int32 = 0) : CrystalLLM::Message
    marked("Earlier summary.", {kept: kept, left_out: left_out})
  end

  # A summary row that was never stored.
  def self.abandoned : CrystalLLM::Message
    marked("", {} of String => Int32)
  end

  def self.compaction(at : Int32? = nil, *, instructions : String? = nil, model : CrystalLLM::Model? = nil,
                      keep : Array(CrystalLLM::Message) = [] of CrystalLLM::Message,
                      stored_path : Proc(CrystalLLM::Attachment, String?)? = nil) : Compaction
    options = {} of String => JSON::Any
    options["at"] = JSON::Any.new(at.to_i64) if at
    options["instructions"] = JSON::Any.new(instructions) if instructions
    Compaction.new(options, model || FakeLLM.model("fake-1"), keep: keep, stored_path: stored_path)
  end

  def self.model_with(window : Int32, long_context_threshold : Int32? = nil) : CrystalLLM::Model
    text_tokens = {"standard" => JSON.parse(%({"input_per_million": 1.0}))}
    if long_context_threshold
      text_tokens["long_context"] = JSON.parse(%({"input_per_million": 2.0}))
      text_tokens["long_context_threshold"] = JSON::Any.new(long_context_threshold.to_i64)
    end
    CrystalLLM::Model.new(JSON.parse({id: "test-model", name: "Test model", provider: "openai", context_window: window,
                                      pricing: {text_tokens: text_tokens}}.to_json).as_h)
  end

  # *count* turns of a question and an answer.
  def self.turns(count : Int32, question : String = "Q", answer : String = "A") : Array(CrystalLLM::Message)
    turns(count, question) { |turn| "#{answer}#{turn}" }
  end

  def self.turns(count : Int32, question : String = "Q", & : Int32 -> String) : Array(CrystalLLM::Message)
    count.times.to_a.flat_map { |turn| [message(:user, "#{question}#{turn}"), message(:assistant, yield turn)] }
  end

  def self.contents(messages : Array(CrystalLLM::Message)) : Array(String?)
    messages.map(&.content)
  end

  def self.call(id : String, name : String = "lookup", input_tokens : Int32? = nil) : CrystalLLM::Message
    message(:assistant, "", tool_calls: [CrystalLLM::ToolCall.new(id: id, name: name)], input_tokens: input_tokens)
  end

  def self.result(id : String, content : String, finish_reason : String? = nil) : CrystalLLM::Message
    message(:tool, content, tool_call_id: id, finish_reason: finish_reason)
  end

  def self.running_turn : Array(CrystalLLM::Message)
    [message(:user, "Q"), call("call_1"), result("call_1", "x" * 30_000),
     call("call_2", input_tokens: 100), result("call_2", "x" * 1_000)]
  end

  def self.plan(messages : Array(CrystalLLM::Message), at : Int32, **options) : Compaction::Plan
    compaction(at).plan(messages, **options).not_nil!
  end

  def self.ruby_png : String
    File.expand_path("../fixtures/ruby.png", __DIR__)
  end
end

describe CrystalLLM::Chat::Compaction do
  describe "#threshold" do
    it "is a share of the context window without at:" do
      CompactionSpec.compaction(model: CompactionSpec.model_with(200_000)).threshold.should eq(120_000)
    end

    it "stays under the price tier for long prompts" do
      CompactionSpec.compaction(model: CompactionSpec.model_with(1_000_000, long_context_threshold: 200_000))
        .threshold.should eq(200_000)
    end

    it "is at most 400,000 tokens on a large window" do
      CompactionSpec.compaction(model: CompactionSpec.model_with(2_000_000)).threshold.should eq(400_000)
    end

    it "takes at: over every default" do
      CompactionSpec.compaction(900_000, model: CompactionSpec.model_with(2_000_000)).threshold.should eq(900_000)
    end

    it "is unknown for a model without a context window, so compaction is never due" do
      compaction = CrystalLLM::Chat::Compaction.new({} of String => JSON::Any, nil)

      compaction.threshold.should be_nil
      compaction.due?([CompactionSpec.message(:user),
                       CompactionSpec.message(:assistant, "Hi", input_tokens: 10**9)]).should be_false
    end
  end

  describe "#plan" do
    it "has nothing to summarize before the first question" do
      CompactionSpec.compaction(10).plan([CompactionSpec.message(:system)]).should be_nil
    end

    it "keeps whole turns, newest first, while they fit a share of the threshold" do
      plan = CompactionSpec.plan(CompactionSpec.turns(6), 60)

      CompactionSpec.contents(plan.covered).should eq(%w[Q0 A0 Q1 A1])
      plan.kept.should eq(8)
    end

    it "keeps more than four turns when they fit" do
      CompactionSpec.compaction(1_000).plan(CompactionSpec.turns(6)).should be_nil
    end

    it "keeps at least the latest turn, however long" do
      list = CompactionSpec.turns(6)
      list[-1] = CompactionSpec.message(:assistant, "a" * 1_000)

      plan = CompactionSpec.plan(list, 1_000)

      CompactionSpec.contents(plan.covered).should eq(%w[Q0 A0 Q1 A1 Q2 A2 Q3 A3 Q4 A4])
      plan.kept.should eq(2)
    end

    it "folds no kept turn into the summary when the turns kept already fit" do
      list = CompactionSpec.turns(6) { "a" * 4_000 }
      list[-1] = CompactionSpec.message(:assistant, "a" * 4_000, input_tokens: 100)

      plan = CompactionSpec.plan(list, 40_000)

      plan.covered.size.should eq(8)
      plan.kept.should eq(4)
    end

    describe "leaving results out first, as between tool rounds" do
      it "does not mark short tool results as left out when the prompt alone exceeds the budget" do
        list = [CompactionSpec.message(:user, "q" * 50_000), CompactionSpec.call("call_1"),
                CompactionSpec.result("call_1", "ok"), CompactionSpec.call("call_2", input_tokens: 45_000),
                CompactionSpec.result("call_2", "ok")]

        CompactionSpec.compaction(40_000).plan(list, mask_first: true).should be_nil
      end

      it "stops the marker at the last result it could leave out" do
        list = [CompactionSpec.message(:user, "q" * 50_000)] + CompactionSpec.running_turn[1, 3] +
               [CompactionSpec.result("call_2", "ok"), CompactionSpec.call("call_3", input_tokens: 45_000),
                CompactionSpec.result("call_3", "ok")]

        CompactionSpec.plan(list, 40_000, mask_first: true).left_out.should eq(3)
      end

      it "only leaves results out when that alone fits" do
        plan = CompactionSpec.plan(CompactionSpec.running_turn, 40_000, mask_first: true)

        plan.covered.should be_empty
        plan.kept.should eq(5)
        plan.left_out.should eq(3)
      end

      it "changes nothing when the latest summary already leaves as much out" do
        compaction = CompactionSpec.compaction(40_000)
        turn = CompactionSpec.running_turn
        marker = compaction.leaving_out(turn, compaction.plan(turn, mask_first: true).not_nil!)
        list = turn + [marker]

        CrystalLLM::Chat::Compaction.view(list)[2].content.should eq(CrystalLLM::Chat::ContextBudget::LEFT_OUT)
        compaction.plan(list, mask_first: true).should be_nil
      end

      it "carries the latest summary into what it records" do
        compaction = CompactionSpec.compaction(40_000)
        list = [CompactionSpec.message(:user, "Earlier"), CompactionSpec.message(:assistant, "Done"),
                CompactionSpec.summary(kept: 0)] + CompactionSpec.running_turn

        marker = compaction.leaving_out(list, compaction.plan(list, mask_first: true).not_nil!)

        marker.content.should eq("Earlier summary.")
        marker.compaction?.should be_true
      end

      it "plans as usual with nothing measured yet" do
        plan = CompactionSpec.plan(CompactionSpec.turns(6), 60, mask_first: true)

        CompactionSpec.contents(plan.covered).should eq(%w[Q0 A0 Q1 A1])
      end
    end

    it "keeps only the latest turn when compact asks" do
      CompactionSpec.plan(CompactionSpec.turns(6), 1_000, latest_only: true).kept.should eq(2)
    end

    it "keeps the turn of a call that still runs in the background" do
      list = CompactionSpec.turns(6)

      plan = CompactionSpec.compaction(1_000, keep: [list[5]]).plan(list, latest_only: true).not_nil!

      CompactionSpec.contents(plan.covered).should eq(%w[Q0 A0 Q1 A1])
    end

    it "folds no turn of a call still running in the background into the summary" do
      list = CompactionSpec.turns(6) { "a" * 4_000 }
      list[-1] = CompactionSpec.message(:assistant, "a" * 4_000, input_tokens: 9_000)

      CompactionSpec.plan(list, 10_000).covered.size.should eq(10)
      CompactionSpec.compaction(10_000, keep: [list[5]]).plan(list).not_nil!.covered.size.should eq(4)
    end

    it "keeps a call with the result that follows it in a later turn" do
      list = [CompactionSpec.message(:user, "Q0"), CompactionSpec.message(:assistant, "A0"),
              CompactionSpec.message(:user, "Q1"), CompactionSpec.call("call_1", "run_tests"),
              CompactionSpec.result("call_1", "Started.", "background"), CompactionSpec.message(:assistant, "A1"),
              CompactionSpec.message(:user, "Q2"), CompactionSpec.result("call_1", "227 passed"),
              CompactionSpec.message(:assistant, "A2")]

      plan = CompactionSpec.plan(list, 1_000, latest_only: true)

      CompactionSpec.contents(plan.covered).should eq(%w[Q0 A0])
    end

    it "covers a call once the result that follows it is covered too" do
      list = [CompactionSpec.message(:user, "Q0"), CompactionSpec.call("call_1", "run_tests"),
              CompactionSpec.result("call_1", "Started.", "background"), CompactionSpec.message(:assistant, "A0"),
              CompactionSpec.message(:user, "Q1"), CompactionSpec.result("call_1", "227 passed"),
              CompactionSpec.message(:assistant, "A1"),
              CompactionSpec.message(:user, "Q2"), CompactionSpec.message(:assistant, "A2")]

      CompactionSpec.plan(list, 1_000, latest_only: true).covered.size.should eq(7)
    end

    it "keeps every turn when each holds the result of a call from the turn before" do
      list = [] of CrystalLLM::Message
      4.times do |turn|
        id = "call_#{turn}"
        list << CompactionSpec.message(:user, "Q#{turn}")
        list << CompactionSpec.result("call_#{turn - 1}", "Done.") if turn > 0
        list << CompactionSpec.call(id, "run_tests")
        list << CompactionSpec.result(id, "Started.", "background")
        list << CompactionSpec.message(:assistant, "A#{turn}")
      end

      CompactionSpec.compaction(1_000).plan(list, latest_only: true).should be_nil
    end

    it "starts where the latest summary stops covering" do
      list = CompactionSpec.turns(3) + [CompactionSpec.summary(kept: 2)] + CompactionSpec.turns(4, "R", "B")

      CompactionSpec.contents(CompactionSpec.plan(list, 60).covered).should eq(%w[Q2 A2])
    end
  end

  describe "#summary" do
    it "refuses a reply that calls a tool, even one that says it stopped" do
      reply = CompactionSpec.message(:assistant, "Let me look.",
        tool_calls: [CrystalLLM::ToolCall.new(id: "call_1", name: "lookup")], finish_reason: "stop")
      plan = CrystalLLM::Chat::Compaction::Plan.new(covered: [] of CrystalLLM::Message, kept: 0, left_out: 0, from: 0)

      expect_raises(CrystalLLM::Error, /tool_calls/) { CompactionSpec.compaction.summary(reply, "openai", plan) }
    end
  end

  describe "#request" do
    it "asks for a summary in fixed sections that updates the earlier one" do
      covered = [CompactionSpec.message(:user, "Look"), CompactionSpec.message(:assistant, "Found it")]

      system, ask = CompactionSpec.compaction.request([CompactionSpec.summary(kept: 0)] + covered, covered)

      instructions = system.content.to_s
      instructions.should start_with("Write a summary of the conversation for an assistant that will continue")
      ["If an earlier summary is given, update it", "## Goal", "## User instructions", "## Findings and decisions",
       "## References", "## Progress", "## Open questions"].each { |text| instructions.should contain(text) }
      ask.content.to_s.should start_with(
        "#{CrystalLLM::Chat::Compaction::EARLIER_SUMMARY}\nEarlier summary.\n\n<conversation>")
    end

    it "refuses a transcript left with nothing but results cut to none of their text" do
      covered = [CompactionSpec.message(:user, "q" * 2_000), CompactionSpec.call("call_1"),
                 CompactionSpec.result("call_1", "x" * 101)]

      expect_raises(CrystalLLM::ContextLengthExceededError) do
        CompactionSpec.compaction(instructions: "Short.").request(covered, covered, window: 260)
      end
    end

    it "refuses a transcript left with nothing but notes of what was left out" do
      covered = [CompactionSpec.message(:user, "q" * 20_000), CompactionSpec.result("call_1", "x" * 20_000)]

      expect_raises(CrystalLLM::ContextLengthExceededError) do
        CompactionSpec.compaction.request(covered, covered, window: 8_192)
      end
    end

    it "names where the assistant can find each attachment again" do
      uploaded = CrystalLLM::UploadedFile.new(id: "file-abc123", filename: "report.pdf", provider: "openai")
      covered = [CompactionSpec.message(:user, "Look",
        attachments: [CompactionSpec.ruby_png, "https://example.com/plan.pdf", uploaded])]
      stored_path = Proc(CrystalLLM::Attachment, String?).new { |attachment| "uploads/#{attachment.filename}" }

      _, ask = CompactionSpec.compaction(stored_path: stored_path).request(covered, covered)

      ask.content.to_s.should contain("ruby.png (uploads/ruby.png in this chat")
      ask.content.to_s.should contain("plan.pdf (https://example.com/plan.pdf)")
      ask.content.to_s.should contain("report.pdf (provider file file-abc123)")
    end

    it "names files and tool calls, and carries the previous summary" do
      call = CrystalLLM::ToolCall.new(id: "call_1", name: "lookup", arguments: {"q" => JSON::Any.new("x")})
      covered = [CompactionSpec.message(:user, "Look", attachments: [CompactionSpec.ruby_png]),
                 CompactionSpec.message(:assistant, "", tool_calls: [call])]

      system, ask = CompactionSpec.compaction(instructions: "Keep names.")
        .request([CompactionSpec.summary(kept: 0)] + covered, covered)

      system.content.should eq("Keep names.")
      ask.content.to_s.should start_with("#{CrystalLLM::Chat::Compaction::EARLIER_SUMMARY}\nEarlier summary.")
      ask.content.to_s.should contain("Attached: ruby.png")
      ask.content.to_s.should contain(%(Called lookup (call_1) with {"q":"x"}))
      ask.attachments.should be_empty
    end
  end

  describe "#request with the summary model window" do
    window = 20_000

    it "cuts each tool result, then leaves out the oldest results, then the oldest messages" do
      compaction = CompactionSpec.compaction
      covered = 4.times.to_a.flat_map do |turn|
        [CompactionSpec.message(:user, "u" * 2_000), CompactionSpec.result("call_#{turn}", "x" * 30_000),
         CompactionSpec.message(:assistant, "Answer #{turn}")]
      end

      request = compaction.request(covered, covered, window: window)

      request.sum(&.content.to_s.size).should be <= (window - compaction.output_room(window)) * 2
      request.last.content.to_s.should contain(CrystalLLM::Chat::ContextBudget::LEFT_OUT)
      request.last.content.to_s.should contain("Answer 3")
    end

    it "leaves the oldest messages out with a note when results alone do not make room" do
      compaction = CompactionSpec.compaction
      covered = 6.times.to_a.flat_map do |turn|
        [CompactionSpec.message(:user, "u" * 6_000), CompactionSpec.message(:assistant, "Answer #{turn}")]
      end

      request = compaction.request(covered, covered, window: window)

      request.sum(&.content.to_s.size).should be <= (window - compaction.output_room(window)) * 2
      request.last.content.to_s.should contain(CrystalLLM::Chat::Compaction::EARLIER_LEFT_OUT)
      request.last.content.to_s.should contain("Answer 5")
    end
  end

  describe "#request with a small summary model window" do
    it "leaves the summary a share of the window and sends what fits in the rest" do
      covered = CompactionSpec.turns(3, "Question ", "Answer ")
      compaction = CompactionSpec.compaction

      request = compaction.request(covered, covered, window: 8_192)

      compaction.output_room(8_192).should eq(2_048)
      compaction.output_room(nil).should eq(CrystalLLM::Chat::Compaction::SUMMARY_ROOM)
      request.last.content.to_s.should contain("Question 0")
      request.last.content.to_s.should contain("Answer 2")
      request.last.content.to_s.should_not contain(CrystalLLM::Chat::Compaction::EARLIER_LEFT_OUT)
    end

    it "refuses a transcript that had to be left out entirely" do
      covered = [CompactionSpec.message(:user, "u" * 100_000), CompactionSpec.message(:assistant, "a" * 100_000)]

      expect_raises(CrystalLLM::ContextLengthExceededError) do
        CompactionSpec.compaction.request(covered, covered, window: 8_192)
      end
    end
  end

  describe ".view" do
    it "counts neither a summary row that was never stored nor one after the summary" do
      abandoned = CompactionSpec.abandoned
      list = [CompactionSpec.message(:user, "Q1"), CompactionSpec.message(:assistant, "A1"),
              CompactionSpec.message(:user, "Q2"), abandoned, CompactionSpec.message(:assistant, "A2"),
              CompactionSpec.summary(kept: 2), abandoned, CompactionSpec.message(:user, "Next")]

      CompactionSpec.contents(CrystalLLM::Chat::Compaction.view(list)).should eq(
        ["#{CrystalLLM::Chat::Compaction::STANDS_IN}\nEarlier summary.", CrystalLLM::Chat::Compaction::ACKNOWLEDGED,
         "Q2", "A2", "Next"])
      CrystalLLM::Chat::Compaction.summary?(abandoned).should be_false
    end

    it "keeps a provider compaction among the turns a summary keeps" do
      provider = CompactionSpec.message(:assistant, "",
        raw_content: JSON.parse({"output" => %w[], CrystalLLM::Message::COMPACTION => ({} of String => String)}.to_json))
      list = [CompactionSpec.message(:user, "Q1"), CompactionSpec.message(:assistant, "A1"), provider,
              CompactionSpec.message(:user, "Q2"), CompactionSpec.message(:assistant, "A2"),
              CompactionSpec.summary(kept: 3)]

      view = CrystalLLM::Chat::Compaction.view(list)

      view.size.should eq(5)
      view[2].should be(provider)
      view[3].should be(list[3])
      view[4].should be(list[4])
    end

    it "covers from where the latest summary stops, past a summary row that was never stored" do
      list = CompactionSpec.turns(2) + [CompactionSpec.abandoned, CompactionSpec.summary(kept: 2)] +
             CompactionSpec.turns(5, "R", "B")

      CompactionSpec.contents(CompactionSpec.plan(list, 60).covered).should eq(%w[Q1 A1 R0 B0])
    end

    it "replaces the results the summary leaves out with a note, and nothing else" do
      list = [CompactionSpec.message(:user, "Q"), CompactionSpec.result("call_1", "x" * 500),
              CompactionSpec.message(:assistant, "A"), CompactionSpec.summary(kept: 3, left_out: 2),
              CompactionSpec.message(:user, "Next")]

      view = CrystalLLM::Chat::Compaction.view(list)

      view.first(2).map(&.role).should eq(%w[user assistant])
      CompactionSpec.contents(view).should eq(
        ["#{CrystalLLM::Chat::Compaction::STANDS_IN}\nEarlier summary.", CrystalLLM::Chat::Compaction::ACKNOWLEDGED,
         "Q", CrystalLLM::Chat::ContextBudget::LEFT_OUT, "A", "Next"])
    end
  end
end
