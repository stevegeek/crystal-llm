# Crystal-only: QueuedMessage and the queue contract it works with.

require "./spec_helper"

# A queue that holds messages the way a chat's does.
private class SpecQueue
  include CrystalLLM::QueuedMessage::Queue

  getter messages = [] of CrystalLLM::QueuedMessage

  def delete(message : CrystalLLM::QueuedMessage) : CrystalLLM::QueuedMessage?
    index = messages.index { |queued| queued.id == message.id }
    messages.delete_at(index) if index
  end
end

private class SpecSender
  include CrystalLLM::Accounting::Usage::Owner
end

describe CrystalLLM::QueuedMessage do
  it "holds what was queued" do
    sender = SpecSender.new
    queued = CrystalLLM::QueuedMessage.new(content: "Use the EU file instead", sender: sender)

    queued.content.should eq("Use the EU file instead")
    queued.attachments.should be_nil
    queued.sender.should be(sender)
    queued.steer?.should be_true
    queued.id.should match(/\A[0-9a-f-]{36}\z/)
    (Time.local - queued.queued_at).should be < 1.minute
    CrystalLLM::QueuedMessage.new(content: "Later", steer: false, sender: "ops").steer?.should be_false
  end

  it "gives each message an id of its own" do
    CrystalLLM::QueuedMessage.new(content: "a").id.should_not eq(CrystalLLM::QueuedMessage.new(content: "a").id)
  end

  it "keeps the attachments as given, without reading them" do
    CrystalLLM::QueuedMessage.new(content: "Check this", attachments: "missing.pdf").attachments.should eq("missing.pdf")

    attachment = CrystalLLM::Attachment.new("spec/fixtures/ruby.txt")
    listed = CrystalLLM::QueuedMessage.new(content: "Both", attachments: ["missing.pdf", attachment]).attachments
    listed.should eq(["missing.pdf", attachment])

    grouped = CrystalLLM::QueuedMessage.new(content: "Grouped", attachments: {images: ["a.png"], docs: "b.pdf"})
    grouped.attachments.should eq({"images" => ["a.png"], "docs" => "b.pdf"})
  end

  it "joins as a message whose attachments are wrapped" do
    given = CrystalLLM::QueuedMessage.new(content: "Grouped", attachments: {docs: ["spec/fixtures/ruby.txt"]}).attachments
    message = CrystalLLM::Message.new(role: :user, content: "Grouped", attachments: given)

    message.attachments.map(&.filename).should eq(["ruby.txt"])
  end

  it "withdraws from its queue once" do
    queue = SpecQueue.new
    queued = CrystalLLM::QueuedMessage.new(content: "Use the EU file instead", queue: queue)
    queue.messages << queued

    queued.withdraw.should be_true
    queued.withdraw.should be_false
    queue.messages.should be_empty
  end

  it "cannot withdraw without a queue" do
    CrystalLLM::QueuedMessage.new(content: "Hello").withdraw.should be_false
  end

  it "requeues a copy on another queue" do
    original_queue = SpecQueue.new
    copied_queue = SpecQueue.new
    queued = CrystalLLM::QueuedMessage.new(content: "Hello", queue: original_queue)
    original_queue.messages << queued
    copy = queued.requeue(copied_queue)
    copied_queue.messages << copy

    copy.id.should eq(queued.id)
    copy.withdraw.should be_true
    copied_queue.messages.should be_empty
    original_queue.messages.size.should eq(1)
  end

  it "inspects as one line" do
    queued = CrystalLLM::QueuedMessage.new(content: "Hello")

    queued.inspect.should eq(%(#<CrystalLLM::QueuedMessage id: "#{queued.id}", content: "Hello", steer: true>))
  end
end
