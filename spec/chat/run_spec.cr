# ported from spec/ruby_llm/chat/run_spec.rb @ ruby_llm 2.2.3. ruby_llm
# stubs `Accounting::Usage.record`; here a ledger receives what it records.

require "../spec_helper"
require "../support/chat_helpers"

module ChatRunSpec
  class RecordingLedger < CrystalLLM::Accounting::Usage::Ledger
    getter entries = [] of CrystalLLM::Accounting::Usage::Entry

    def record(entry : CrystalLLM::Accounting::Usage::Entry) : Nil
      @entries << entry
    end
  end
end

describe CrystalLLM::Chat::Run do
  it "reports usage through the usage event" do
    ledger = ChatRunSpec::RecordingLedger.new
    CrystalLLM::Accounting::Usage.ledger = ledger
    entry = CrystalLLM::Accounting::Usage::Entry.new(operation: :chat, provider: "fake", model: "fake-1",
      status: :succeeded)

    CrystalLLM::Chat::Run.new.record_usage(entry)

    ledger.entries.size.should eq(1)
    ledger.entries.first.should be(entry)
  end

  it "has nothing to consult on its own" do
    run = CrystalLLM::Chat::Run.new

    run.record_progress(CrystalLLM::Message.new(role: :assistant, content: "")).should be_nil
    run.cancellation_requested?.should be_false
    run.interrupted_by?(Exception.new).should be_false
  end

  it "is shared by a copy of the chat" do
    run = CrystalLLM::Chat::Run.new
    chat = ChatSpec.chat
    chat.run = run

    chat.dup.@run.should be(run)
  end
end
