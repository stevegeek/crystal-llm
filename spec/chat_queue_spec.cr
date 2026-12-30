# ported from spec/ruby_llm/chat_queue_spec.rb @ ruby_llm 2.3.0. ruby_llm
# stubs `provider.complete`; these examples script the provider instead,
# and threads are fibers. Roles are Strings, and so are events and a
# message's sender, where ruby_llm uses Symbols. "runs after_message for a
# message that joined before a later one failed" fails on a missing
# attachment, where ruby_llm stubs `Chat#add_message`. Not ported: the examples
# whose Timeout interrupts a join, a callback, or the taking of messages
# ("keeps the message queued and out of the conversation when a timeout
# stops the callback", "keeps a message in one place when a timeout arrives
# just after it joins", "keeps the messages queued when a timeout arrives as
# they are taken", and "keeps later messages queued, and the joined one out,
# when a timeout stops after_message"): nothing raises into a running fiber.

require "./spec_helper"
require "./support/chat_helpers"

module ChatQueueSpec
  alias Transcript = Array({String, String})

  class_getter requests = [] of Transcript
  class_getter responses = [] of CrystalLLM::Message
  class_getter during_request = [] of Proc(Nil)
  class_getter events = [] of Array(String)

  class Echo < CrystalLLM::Tool
    description "Echoes the given text"
    parameter :text, description: "Text to echo"

    def self.tool_name : String
      "echo"
    end

    def execute(text : String)
      text
    end
  end

  class ApprovedEcho < Echo
    requires_approval
  end

  def self.reset : Nil
    requests.clear
    responses.clear
    during_request.clear
    events.clear
  end

  # A chat whose provider records each request's transcript, runs the next
  # `during_request` Proc, and answers with the next of `responses`, or
  # "Done".
  def self.chat : CrystalLLM::Chat
    reply = Proc(ChatSpec::Call, CrystalLLM::Message).new do |call|
      requests << call.messages.map { |message| {message.role, message.content.to_s} }
      during_request.shift?.try(&.call)
      responses.shift? || answer("Done")
    end
    ChatSpec.script(Array.new(500) { reply.as(ChatSpec::Reply) })
    ChatSpec.scripted_chat.with_tools(Echo)
  end

  def self.answer(content : String) : CrystalLLM::Message
    CrystalLLM::Message.new(role: :assistant, content: content, input_tokens: 1, output_tokens: 1)
  end

  def self.tool_call(id : String = "call_1", text : String = "hello") : CrystalLLM::Message
    CrystalLLM::Message.new(role: :assistant, content: "", input_tokens: 1, output_tokens: 1,
      tool_calls: [CrystalLLM::ToolCall.new(id: id, name: "echo", arguments: {"text" => JSON::Any.new(text)})])
  end

  def self.transcript(chat : CrystalLLM::Chat) : Transcript
    chat.messages.map { |message| {message.role, message.content.to_s} }
  end
end

describe CrystalLLM::Chat do
  before_each { ChatQueueSpec.reset }

  describe "#queue" do
    it "stores the message without touching the conversation" do
      chat = ChatQueueSpec.chat
      queued = chat.queue("Use the EU file", with: "q3.pdf", sender: "alice")

      queued.content.should eq("Use the EU file")
      queued.attachments.should eq("q3.pdf")
      queued.sender.should eq("alice")
      queued.steer?.should be_true
      queued.id.should be_a(String)
      queued.queued_at.should be_a(Time)
      chat.queued_messages.should eq([queued])
      chat.messages.should be_empty
      ChatQueueSpec.requests.should be_empty
    end

    it "lists queued messages oldest first" do
      chat = ChatQueueSpec.chat
      first = chat.queue("First")
      second = chat.queue("Second", steer: false)

      chat.queued_messages.should eq([first, second])
    end

    it "leaves the chat complete for a message that waits, and incomplete for one that steers" do
      chat = ChatQueueSpec.chat
      chat.ask("Hello")
      chat.queue("Later", steer: false)

      chat.complete?.should be_true

      chat.queue("Now")

      chat.complete?.should be_false
    end

    it "accepts messages from another thread while the loop runs" do
      chat = ChatQueueSpec.chat
      started = Channel(Bool).new
      queued = Channel(Bool).new
      done = Channel(Nil).new
      spawn do
        started.receive
        chat.queue("From another thread")
        queued.send(true)
        done.send(nil)
      end
      ChatQueueSpec.during_request << -> do
        started.send(true)
        queued.receive
        nil
      end

      chat.ask("Hello")
      done.receive

      ChatQueueSpec.requests.last.should eq([{"user", "Hello"}, {"assistant", "Done"}, {"user", "From another thread"}])
      chat.queued_messages.should be_empty
    end
  end

  describe "steering" do
    it "joins after a round of tool results, before the next request" do
      chat = ChatQueueSpec.chat
      ChatQueueSpec.responses.push(ChatQueueSpec.tool_call, ChatQueueSpec.answer("Echoed, in the EU"))
      chat.before_tool_call { chat.queue("Use the EU file") }

      chat.ask("Echo hello")

      ChatQueueSpec.requests.last.should eq(
        [{"user", "Echo hello"}, {"assistant", ""}, {"tool", "hello"}, {"user", "Use the EU file"}]
      )
      chat.messages.last.content.should eq("Echoed, in the EU")
      chat.queued_messages.should be_empty
    end

    it "extends a turn whose final answer was being written" do
      chat = ChatQueueSpec.chat
      ChatQueueSpec.responses.push(ChatQueueSpec.answer("First answer"), ChatQueueSpec.answer("Second answer"))
      ChatQueueSpec.during_request << -> { chat.queue("One more thing"); nil }

      response = chat.ask("Hello")

      response.content.should eq("Second answer")
      ChatQueueSpec.transcript(chat).should eq(
        [{"user", "Hello"}, {"assistant", "First answer"}, {"user", "One more thing"}, {"assistant", "Second answer"}]
      )
    end

    it "joins several messages at one boundary as separate user messages, oldest first" do
      chat = ChatQueueSpec.chat
      ChatQueueSpec.during_request << -> do
        chat.queue("First")
        chat.queue("Second")
        nil
      end

      chat.ask("Hello")

      ChatQueueSpec.requests.last.last(2).should eq([{"user", "First"}, {"user", "Second"}])
    end

    it "runs after_message with the user message it becomes, before the next before_message" do
      chat = ChatQueueSpec.chat
      events = ChatQueueSpec.events
      chat.after_message { |message| events << ["message", message.role, message.content.to_s] }
      chat.before_message { events << ["before_message"] }
      ChatQueueSpec.during_request << -> { chat.queue("Steer"); nil }

      chat.ask("Hello")

      events.should eq(
        [["before_message"], ["message", "assistant", "Done"], ["message", "user", "Steer"],
         ["before_message"], ["message", "assistant", "Done"]]
      )
    end

    it "is never taken while the chat is waiting, and joins once the round is answered" do
      chat = ChatQueueSpec.chat
      chat.with_tools(nil).with_tools(ChatQueueSpec::ApprovedEcho)
      ChatQueueSpec.responses.push(ChatQueueSpec.tool_call)
      ChatQueueSpec.during_request << -> { chat.queue("Steer"); nil }

      chat.ask("Echo hello")

      chat.waiting?.should be_true
      chat.queued_messages.map(&.content).should eq(["Steer"])
      ChatQueueSpec.transcript(chat).last.should eq({"assistant", ""})
      expect_raises(CrystalLLM::PendingToolCallsError) { chat.ask_later("Another") }

      chat.approve(chat.pending_questions.find!(&.approval?))
      chat.complete

      ChatQueueSpec.requests.last.should eq([{"user", "Echo hello"}, {"assistant", ""}, {"tool", "hello"}, {"user", "Steer"}])
    end
  end

  describe "a resumed turn" do
    it "takes only steering messages when it resumes after an approval" do
      chat = ChatQueueSpec.chat
      chat.with_tools(nil).with_tools(ChatQueueSpec::ApprovedEcho)
      ChatQueueSpec.responses.push(ChatQueueSpec.tool_call, ChatQueueSpec.answer("Echoed"))
      ChatQueueSpec.during_request << -> do
        chat.queue("Afterwards", steer: false)
        chat.queue("Steer")
        nil
      end

      chat.ask("Echo hello")
      chat.approve(chat.pending_questions.find!(&.approval?))
      response = chat.complete

      response.try(&.content).should eq("Echoed")
      ChatQueueSpec.requests.last.should eq([{"user", "Echo hello"}, {"assistant", ""}, {"tool", "hello"}, {"user", "Steer"}])
      chat.queued_messages.map(&.content).should eq(["Afterwards"])
      chat.complete?.should be_true
    end

    it "takes only steering messages when it resumes after its tool results" do
      chat = ChatQueueSpec.chat
      ChatQueueSpec.responses.push(ChatQueueSpec.tool_call)
      chat.ask_later("Echo hello").step
      chat.step
      chat.queue("Afterwards", steer: false)

      chat.complete

      ChatQueueSpec.transcript(chat).last.should eq({"assistant", "Done"})
      chat.queued_messages.map(&.content).should eq(["Afterwards"])
    end
  end

  describe "#around_join" do
    it "wraps each join, and join.call returns the message it added" do
      chat = ChatQueueSpec.chat
      events = ChatQueueSpec.events
      chat.around_join do |queued, join|
        events << ["before", queued.content.to_s, chat.messages.size.to_s]
        message = join.call.not_nil!
        events << ["after", message.role, message.content.to_s]
      end
      chat.after_message { |message| events << ["joined", message.content.to_s] if message.role == "user" }
      chat.queue("Steer")

      chat.complete

      events.should eq([["before", "Steer", "0"], ["after", "user", "Steer"], ["joined", "Steer"]])
      ChatQueueSpec.transcript(chat).should eq([{"user", "Steer"}, {"assistant", "Done"}])
    end

    it "nests several callbacks in the order they were registered" do
      chat = ChatQueueSpec.chat
      events = ChatQueueSpec.events
      chat.around_join do |_queued, join|
        events << ["outer_before"]
        events << ["outer_got", join.call.try(&.content).to_s]
      end
      chat.around_join do |_queued, join|
        events << ["inner_before"]
        join.call
        events << ["inner_after"]
      end
      chat.queue("Hello")

      chat.complete

      events.should eq([["outer_before"], ["inner_before"], ["inner_after"], ["outer_got", "Hello"]])
      ChatQueueSpec.transcript(chat).count { |(role, content)| role == "user" && content == "Hello" }.should eq(1)
    end

    it "withdraws a message whose callback never joins it, and the turn goes on" do
      chat = ChatQueueSpec.chat
      events = ChatQueueSpec.events
      chat.around_join { |queued, join| join.call unless queued.content == "Never mind" }
      chat.after_message { |message| events << ["joined", message.content.to_s] if message.role == "user" }
      chat.queue("Never mind")
      chat.queue("Keep this")

      response = chat.complete

      response.try(&.content).should eq("Done")
      ChatQueueSpec.transcript(chat).should eq([{"user", "Keep this"}, {"assistant", "Done"}])
      events.should eq([["joined", "Keep this"]])
      chat.queued_messages.should be_empty
    end

    it "keeps the message queued and out of the conversation when the callback raises" do
      chat = ChatQueueSpec.chat
      chat.around_join do |_queued, join|
        join.call
        raise IO::Error.new("audit failed")
      end
      chat.queue("Hello")

      expect_raises(IO::Error) { chat.complete }
      chat.messages.should be_empty
      chat.queued_messages.map(&.content).should eq(["Hello"])
      ChatQueueSpec.requests.should be_empty
    end

    it "takes the joined message out when the callback removed earlier messages before raising" do
      chat = ChatQueueSpec.chat
      chat.with_instructions("Be brief")
      chat.around_join do |_queued, join|
        chat.with_instructions(nil)
        join.call
        raise IO::Error.new("audit failed")
      end
      chat.queue("Hello")

      expect_raises(IO::Error) { chat.complete }
      chat.messages.should be_empty
      chat.queued_messages.map(&.content).should eq(["Hello"])
    end

    it "rejects attributes for join on a plain chat" do
      chat = ChatQueueSpec.chat
      chat.around_join { |queued, join| join.call(sender: queued.sender.to_s) }
      chat.queue("Hello", sender: "alice")

      expect_raises(ArgumentError, /persisted chat/) { chat.complete }
      chat.queued_messages.map(&.content).should eq(["Hello"])
    end

    it "registers the same block once" do
      chat = ChatQueueSpec.chat
      events = ChatQueueSpec.events
      callback = ->(_queued : CrystalLLM::QueuedMessage, join : CrystalLLM::Chat::Join) do
        events << ["around"]
        join.call
        nil
      end
      chat.around_join(&callback).around_join(&callback)
      chat.queue("Hello")

      chat.complete

      events.should eq([["around"]])
    end
  end

  describe "#join_queued_messages" do
    it "joins every queued message without asking the model, and returns them" do
      chat = ChatQueueSpec.chat
      events = ChatQueueSpec.events
      chat.around_join do |_queued, join|
        events << ["around"]
        join.call
      end
      chat.after_message { |message| events << ["joined", message.content.to_s] }
      chat.queue("Steer")
      chat.queue("Wait", steer: false)

      joined = chat.join_queued_messages

      joined.should be_a(Array(CrystalLLM::Message))
      joined.map(&.content).should eq(%w[Steer Wait])
      events.should eq([["around"], ["joined", "Steer"], ["around"], ["joined", "Wait"]])
      ChatQueueSpec.transcript(chat).should eq([{"user", "Steer"}, {"user", "Wait"}])
      chat.queued_messages.should be_empty
      ChatQueueSpec.requests.should be_empty
    end

    it "leaves out a message an around_join withdrew" do
      chat = ChatQueueSpec.chat
      chat.around_join { |queued, join| join.call if queued.steer? }
      chat.queue("Steer")
      chat.queue("Wait", steer: false)

      chat.join_queued_messages.map(&.content).should eq(["Steer"])
      chat.queued_messages.should be_empty
    end

    it "returns an empty list when nothing is queued" do
      ChatQueueSpec.chat.join_queued_messages.should eq([] of CrystalLLM::Message)
    end

    it "raises while tool calls are pending" do
      chat = ChatQueueSpec.chat
      chat.with_tools(nil).with_tools(ChatQueueSpec::ApprovedEcho)
      ChatQueueSpec.responses.push(ChatQueueSpec.tool_call)
      chat.ask("Echo hello")
      chat.queue("Steer")

      expect_raises(CrystalLLM::PendingToolCallsError) { chat.join_queued_messages }
      chat.queued_messages.map(&.content).should eq(["Steer"])
    end
  end

  describe "steer: false" do
    it "waits for the turn to end, and the next complete takes it" do
      chat = ChatQueueSpec.chat
      ChatQueueSpec.responses.push(ChatQueueSpec.tool_call, ChatQueueSpec.answer("First answer"),
        ChatQueueSpec.answer("Second answer"))
      chat.before_tool_call { chat.queue("Afterwards", steer: false) }

      first = chat.ask("Echo hello")

      first.content.should eq("First answer")
      chat.complete?.should be_true
      chat.queued_messages.map(&.content).should eq(["Afterwards"])

      second = chat.complete

      second.try(&.content).should eq("Second answer")
      ChatQueueSpec.transcript(chat).last(2).should eq([{"user", "Afterwards"}, {"assistant", "Second answer"}])
      chat.queued_messages.should be_empty
    end

    it "waits through a complete that answers the question ask_later staged" do
      chat = ChatQueueSpec.chat
      chat.ask_later("Summarize Q3")
      chat.queue("Then email it", steer: false)

      chat.complete.try(&.content).should eq("Done")
      ChatQueueSpec.requests.should eq([[{"user", "Summarize Q3"}]])
      chat.complete?.should be_true
      chat.queued_messages.map(&.content).should eq(["Then email it"])
    end

    it "is overtaken by steering messages queued after it" do
      chat = ChatQueueSpec.chat
      ChatQueueSpec.during_request << -> do
        chat.queue("Wait", steer: false)
        chat.queue("Steer")
        nil
      end

      chat.ask("Hello")

      ChatQueueSpec.transcript(chat).should eq([{"user", "Hello"}, {"assistant", "Done"}, {"user", "Steer"}, {"assistant", "Done"}])
      chat.queued_messages.map(&.content).should eq(["Wait"])

      chat.complete

      ChatQueueSpec.transcript(chat).last(2).should eq([{"user", "Wait"}, {"assistant", "Done"}])
    end
  end

  describe "the next ask, complete, or step" do
    it "keeps later messages queued, and the joined one out, when after_message raises" do
      chat = ChatQueueSpec.chat
      chat.after_message { |_message| raise IO::Error.new("callback failed") }
      chat.queue "First"
      chat.queue "Second"

      expect_raises(IO::Error) { chat.ask "Hello" }
      chat.queued_messages.map(&.content).should eq(["Second"])
    end

    it "takes every queued message, in order, before the new question" do
      chat = ChatQueueSpec.chat
      chat.ask("Hello")
      chat.queue("Wait", steer: false)
      chat.queue("Steer")

      chat.ask("New question")

      ChatQueueSpec.requests.last[2..].should eq([{"user", "Wait"}, {"user", "Steer"}, {"user", "New question"}])
    end

    it "takes them on a chat with no messages yet" do
      chat = ChatQueueSpec.chat
      chat.queue("Hello", steer: false)

      chat.complete.try(&.content).should eq("Done")
      ChatQueueSpec.transcript(chat).should eq([{"user", "Hello"}, {"assistant", "Done"}])
    end

    it "takes them in a single step" do
      chat = ChatQueueSpec.chat
      chat.ask("Hello")
      chat.queue("Wait", steer: false)

      chat.step.try(&.content).should eq("Done")
      ChatQueueSpec.requests.last.last.should eq({"user", "Wait"})
    end

    it "keeps a message that fails to join queued, with the ones after it" do
      chat = ChatQueueSpec.chat
      chat.queue("First")
      chat.queue("Broken", with: "missing.pdf")
      chat.queue("Last")

      expect_raises(File::NotFoundError) { chat.complete }
      ChatQueueSpec.transcript(chat).should eq([{"user", "First"}])
      chat.queued_messages.map(&.content).should eq(%w[Broken Last])
    end

    it "runs after_message for a message that joined before a later one failed" do
      joined = [] of String?
      chat = ChatQueueSpec.chat
      chat.after_message { |message| joined << message.content }
      chat.queue("First")
      chat.queue("Second", with: "missing.pdf")

      expect_raises(File::NotFoundError) { chat.ask("Hello") }
      joined.should eq(["First"])
      chat.queued_messages.map(&.content).should eq(["Second"])
    end

    it "keeps them queued when the chat is cancelled, and the turn takes the steering ones after" do
      chat = ChatQueueSpec.chat
      ChatQueueSpec.during_request << -> do
        chat.queue("Steer")
        chat.queue("Wait", steer: false)
        chat.cancel
        nil
      end

      expect_raises(CrystalLLM::CancelledError) { chat.ask("Hello") }
      chat.queued_messages.map(&.content).should eq(%w[Steer Wait])
      ChatQueueSpec.transcript(chat).should eq([{"user", "Hello"}])

      chat.complete

      ChatQueueSpec.requests.last.should eq([{"user", "Hello"}, {"user", "Steer"}])
      chat.queued_messages.map(&.content).should eq(["Wait"])
    end
  end

  describe "#dup" do
    it "gives the copy its own queue, which adds to the copy" do
      chat = ChatQueueSpec.chat
      waiting = chat.queue("Shared")
      copy = chat.dup
      ChatQueueSpec.responses.push(ChatQueueSpec.answer("Copied"))

      copy.queue("Copy only")
      copy.complete

      chat.queued_messages.should eq([waiting])
      chat.messages.should be_empty
      copy.messages.map(&.content).should eq(["Shared", "Copy only", "Copied"])
      copy.queued_messages.should be_empty
    end

    it "withdraws a copied message from the chat it is listed on" do
      chat = ChatQueueSpec.chat
      chat.queue("Shared")
      copy = chat.dup

      copy.queued_messages.first.withdraw.should be_true
      copy.queued_messages.should be_empty
      chat.queued_messages.map(&.content).should eq(["Shared"])
      chat.queued_messages.first.withdraw.should be_true
      chat.queued_messages.should be_empty
    end

    it "gives the copy the around_join callbacks, and keeps its own to itself" do
      chat = ChatQueueSpec.chat
      events = ChatQueueSpec.events
      chat.around_join do |_queued, join|
        events << ["shared"]
        join.call
      end
      copy = chat.dup
      copy.around_join do |_queued, join|
        events << ["copy_only"]
        join.call
      end
      ChatQueueSpec.responses.push(ChatQueueSpec.answer("Copied"))

      chat.queue("Original")
      chat.join_queued_messages
      copy.queue("Copy")
      copy.join_queued_messages

      events.should eq([["shared"], ["shared"], ["copy_only"]])
    end
  end

  describe "#withdraw" do
    it "takes a message out of the queue" do
      chat = ChatQueueSpec.chat
      queued = chat.queue("Never mind")

      chat.withdraw(queued).should be_true
      chat.withdraw(queued.id).should be_false
      chat.queued_messages.should be_empty

      chat.complete

      ChatQueueSpec.requests.should be_empty
    end

    it "returns false once the loop took the message" do
      chat = ChatQueueSpec.chat
      queued = chat.queue("Hello")
      chat.complete

      chat.withdraw(queued).should be_false
    end

    it "lets exactly one of withdraw and the loop win a race" do
      ChatQueueSpec.chat
      100.times do
        racing = ChatSpec.scripted_chat
        queued = racing.queue("Race")
        withdrawn = nil.as(Bool?)
        done = Channel(Nil).new
        spawn do
          withdrawn = racing.withdraw(queued)
          done.send(nil)
        end
        racing.step
        done.receive

        taken = racing.messages.count { |message| message.content == "Race" }
        [{true, 0}, {false, 1}].should contain({withdrawn, taken})
      end
    end
  end

  describe "QueuedMessage#withdraw" do
    it "takes the message out of the queue of the chat it was queued on" do
      chat = ChatQueueSpec.chat
      queued = chat.queue("Never mind")
      kept = chat.queue("Keep this")

      queued.withdraw.should be_true
      queued.withdraw.should be_false
      chat.queued_messages.should eq([kept])
    end

    it "returns false once the loop took the message" do
      chat = ChatQueueSpec.chat
      queued = chat.queue("Hello")
      chat.complete

      queued.withdraw.should be_false
      ChatQueueSpec.transcript(chat).first.should eq({"user", "Hello"})
    end
  end
end
