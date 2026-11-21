# ported from spec/ruby_llm/evaluation_persistence_spec.rb @ ruby_llm 2.2.3
#
# ruby_llm's examples use its Rails models. Here an application record is
# any object with `to_llm`, and the usage rows are what a
# `Accounting::Usage::Ledger` records. The persisted-chat variant of the
# second example (`chat_id` on the row) belongs to the Rails integration and
# is not ported.
require "./spec_helper"
require "./support/evaluation_helpers"

class PersistenceSpecRecord
  def initialize(@chat : CrystalLLM::Chat)
  end

  def to_llm : CrystalLLM::Chat
    @chat
  end
end

class PersistenceSpecOwner
  include CrystalLLM::Accounting::Usage::Owner
end

class PersistenceSpecLedger < CrystalLLM::Accounting::Usage::Ledger
  getter entries = [] of CrystalLLM::Accounting::Usage::Entry

  def record(entry : CrystalLLM::Accounting::Usage::Entry) : Nil
    @entries << entry
  end
end

class PersistenceSpecRecords < CrystalLLM::Evaluation
  evaluator false
  class_property record : PersistenceSpecRecord? = nil

  def perform(input)
    self.class.record.not_nil!
  end

  def assertions
    assert_equal "Welcome", output
    assert_equal %w[user assistant], messages.map(&.role)
  end
end

class PersistenceSpecUsage < CrystalLLM::Evaluation
  evaluator model: EvalSpec::JUDGE_MODEL, provider: :fakeops
  evaluation :correct, "The output greets the user", minimum: 0.8
  class_property chat : CrystalLLM::Chat? = nil

  def perform(input)
    self.class.chat.not_nil!.ask(input.as_s).content
  end
end

describe CrystalLLM::Evaluation do
  it "evaluates application-owned chat records through the existing conversion boundary" do
    chat = ChatSpec.chat
    chat.add_message(role: :user, content: "Hello")
    chat.add_message(role: :assistant, content: "Welcome", finish_reason: "stop")
    PersistenceSpecRecords.record = PersistenceSpecRecord.new(chat)
    cases = [CrystalLLM::Evaluation::Case.new(name: "persisted", inputs: 1)]
    report = PersistenceSpecRecords.run(dataset: cases)

    report.passed?.should be_true
    report.first.result.try(&.value?(PersistenceSpecRecord)).should_not be_nil
    report.first.evidence.not_nil!["messages"].size.should eq(2)
  end

  it "records task and native evaluator attempts once" do
    ledger = PersistenceSpecLedger.new
    owner = PersistenceSpecOwner.new
    EvalSpec.with_servers([FakeLLM.message("Hello", input: 9, output: 2)], [EvalSpec.judgment(correct: 0.9, input: 11)]) do
      CrystalLLM::Accounting::Usage.ledger = ledger
      PersistenceSpecUsage.chat = CrystalLLM.chat(model: "fake-1")
      dataset = [CrystalLLM::Evaluation::Case.new(name: "greeting", inputs: "Hi")]
      report = CrystalLLM.with_owner(owner) { PersistenceSpecUsage.run(dataset: dataset) }

      rows = ledger.entries
      rows.size.should eq(2)
      report.passed?.should be_true
      rows.map(&.operation).should eq(%w[chat judgment])
      rows.each { |row| row.owner.should be(owner) }
      report.tokens.to_h.should eq({"input_tokens" => 20, "output_tokens" => 3})
      report.tokens.to_h.should eq(CrystalLLM::Tokens.aggregate(rows.map(&.tokens.as(CrystalLLM::Tokens?))).to_h)
      report.first.task_cost.total.not_nil!.should be_close(rows.first.cost.total.not_nil!, 1e-10)
      report.first.evaluator_cost.to_h.should eq(rows.last.cost.to_h)
    end
  end
end
