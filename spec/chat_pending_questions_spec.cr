# ported from spec/ruby_llm/chat_pending_questions_spec.rb @ ruby_llm 2.3.0.
# ruby_llm stubs `provider.complete`; these examples script the provider
# instead. Threads are fibers, and the two examples that hold one inside a
# method do so in a Chat subclass and in a reopened Question. "says no with
# decline alone" checks instances, as Crystal has no `method_defined?`. The
# `ActionController::Parameters` form is a Hash here, without the field
# it would not permit (see Question).

require "./spec_helper"
require "./support/chat_helpers"

class CrystalLLM::Question
  # Runs between reading a call's questions and writing them back.
  class_property before_answered_input : Proc(Question, Nil)? = nil

  def answered_input(input : Hash(String, JSON::Any), response : Hash(String, JSON::Any)) : Hash(String, JSON::Any)
    @@before_answered_input.try(&.call(self))
    previous_def
  end
end

module ChatPendingQuestionsSpec
  # Holds a refusal between finding the approval pending and recording it.
  class HoldingChat < CrystalLLM::Chat
    getter paused = Channel(Nil).new(1)
    getter resume = Channel(Nil).new(1)

    private def refuse(tool_call : CrystalLLM::ToolCall, note : JSON::Any?) : Nil
      paused.send(nil)
      resume.receive
      super
    end
  end

  # Runs *first*, and *second* once the first is held, then lets go of it.
  def self.race(paused : Channel(Nil), resume : Channel(Nil), first : ->, second : ->) : Nil
    done = Channel(Exception?).new(2)
    run = ->(work : ->) do
      spawn do
        work.call
        done.send(nil)
      rescue error
        done.send(error)
      end
    end
    run.call(first)
    paused.receive
    run.call(second)
    sleep 20.milliseconds
    resume.send(nil)
    2.times { done.receive.try { |error| raise error } }
  end

  class_getter runs = [] of String

  class IssueRefund < CrystalLLM::Tool
    description "Refunds an order"
    requires_approval

    def self.tool_name : String
      "issue_refund"
    end

    def execute(order_id : String)
      ChatPendingQuestionsSpec.runs << order_id
      "Refunded #{order_id}"
    end
  end

  class PickSeat < CrystalLLM::Tool
    description "Asks for a seat"

    def self.tool_name : String
      "pick_seat"
    end

    def execute
      "Seat #{ask("Window or aisle?", choices: %w[window aisle])}"
    end
  end

  class HaltingSeat < CrystalLLM::Tool
    description "Asks for a seat"

    def self.tool_name : String
      "pick_seat"
    end

    def execute
      ask("Window or aisle?", choices: %w[window aisle]) || halt("No seat chosen.")
    end
  end

  class FilingSeat < CrystalLLM::Tool
    description "Asks for a seat"

    def self.tool_name : String
      "pick_seat"
    end

    def execute
      ask("Window or aisle?", choices: %w[window aisle])
      ["Your boarding pass", CrystalLLM::Attachment.new(IO::Memory.new("pass"), filename: "pass.txt")]
    end
  end

  class Profile < CrystalLLM::Tool
    description "Asks who is flying"

    def self.tool_name : String
      "profile"
    end

    def execute
      ask("Who is flying?") do
        string :name
        integer :age
      end.inspect
    end
  end

  class Deploy < CrystalLLM::Tool
    description "Asks two things at once"

    def self.tool_name : String
      "deploy"
    end

    def execute
      questions = %w[environment region].map do |field|
        CrystalLLM::Question.new(field, JSON.parse({
          "message"         => "Which #{field}?",
          "requestedSchema" => {"properties" => {field => {"type" => "string"}}},
        }.to_json).as_h)
      end
      raise CrystalLLM::InputRequiredError.new(name, questions)
    end
  end

  class PlainAgent < CrystalLLM::Agent
  end

  def self.calls(*names : String) : CrystalLLM::Message
    tool_calls = names.to_a.map_with_index do |name, index|
      arguments = name == "issue_refund" ? {"order_id" => JSON::Any.new("4#{index}")} : {} of String => JSON::Any
      CrystalLLM::ToolCall.new(id: "call_#{index + 1}", name: name, arguments: arguments)
    end
    CrystalLLM::Message.new(role: :assistant, content: "", tool_calls: tool_calls)
  end

  def self.answer : CrystalLLM::Message
    CrystalLLM::Message.new(role: :assistant, content: "Done", input_tokens: 1, output_tokens: 1)
  end

  def self.results(chat : CrystalLLM::Chat) : Array(String?)
    chat.messages.select(&.tool_result?).map(&.content)
  end

  def self.chat : CrystalLLM::Chat
    ChatSpec.scripted_chat
  end

  def self.ask_for(chat : CrystalLLM::Chat, *names : String) : CrystalLLM::Message
    ChatSpec.script(calls(*names), answer)
    chat.with_tools(IssueRefund, PickSeat).ask("Go")
  end

  def self.ask_two_at_once(chat : CrystalLLM::Chat) : CrystalLLM::Message
    ChatSpec.script(calls("deploy"), answer)
    chat.with_tools(Deploy).ask("Deploy")
  end
end

describe CrystalLLM::Chat do
  before_each { ChatPendingQuestionsSpec.runs.clear }

  it "lists an approval as a question answered yes or no, before the tool runs" do
    ChatSpec.script
    chat = ChatPendingQuestionsSpec.chat
    response = ChatPendingQuestionsSpec.ask_for(chat, "issue_refund")

    questions = chat.pending_questions
    questions.size.should eq(1)
    question = questions.first
    question.approval?.should be_true
    question.id.should eq(response.tool_calls.values.first.id)
    question.message.should be_nil
    question.fields.should be_empty
    question.url.should be_nil
    question.tool_call.try(&.name).should eq("issue_refund")
    question.tool_call.try(&.arguments).should eq({"order_id" => "40"})
    (chat.waiting? && (chat.pending_questions.any? || chat.pending_tasks.any?(&.input_required?))).should be_true
    ChatPendingQuestionsSpec.runs.should be_empty

    question.approve
    chat.complete

    ChatPendingQuestionsSpec.runs.should eq(["40"])
    ChatPendingQuestionsSpec.results(chat).should eq(["Refunded 40"])
  end

  it "sends the model the default refusal for a declined approval" do
    ChatSpec.script
    chat = ChatPendingQuestionsSpec.chat
    ChatPendingQuestionsSpec.ask_for(chat, "issue_refund")

    chat.pending_questions.first.decline
    chat.complete

    ChatPendingQuestionsSpec.runs.should be_empty
    ChatPendingQuestionsSpec.results(chat).should eq([%({"error":"The user denied the issue_refund tool call."})])
  end

  it "sends the model the person's note as the result of an approval they declined" do
    ChatSpec.script
    chat = ChatPendingQuestionsSpec.chat
    ChatPendingQuestionsSpec.ask_for(chat, "issue_refund")

    chat.decline(chat.pending_questions.first, "The order shipped already")
    chat.complete

    ChatPendingQuestionsSpec.runs.should be_empty
    ChatPendingQuestionsSpec.results(chat).should eq([%({"error":"The order shipped already"})])
  end

  it "adds the person's note to the result of a tool whose question they declined, after ask returns nil" do
    ChatSpec.script
    chat = ChatPendingQuestionsSpec.chat
    ChatPendingQuestionsSpec.ask_for(chat, "pick_seat")

    chat.pending_questions.first.decline("I will choose at the gate")
    chat.complete

    ChatPendingQuestionsSpec.results(chat).should eq(["Seat \n\nThe user declined: I will choose at the gate"])
  end

  it "runs a declined call that is approved after all, without the note" do
    ChatSpec.script
    chat = ChatPendingQuestionsSpec.chat
    response = ChatPendingQuestionsSpec.ask_for(chat, "issue_refund")

    chat.decline(chat.pending_questions.first, "Not yet")
    chat.approve(response.tool_calls.values.first.id.to_s)
    chat.complete

    ChatPendingQuestionsSpec.runs.should eq(["40"])
    ChatPendingQuestionsSpec.results(chat).should eq(["Refunded 40"])
  end

  it "keeps the note a copy of the chat declines with out of the original" do
    ChatSpec.script
    chat = ChatPendingQuestionsSpec.chat
    response = ChatPendingQuestionsSpec.ask_for(chat, "issue_refund")
    id = response.tool_calls.values.first.id.to_s

    chat.dup.decline(id, "Not yet")
    chat.decline(id)
    chat.complete

    ChatPendingQuestionsSpec.results(chat).should eq([%({"error":"The user denied the issue_refund tool call."})])
  end

  it "approves a call the chat has not seen yet without raising" do
    ChatSpec.script
    chat = ChatPendingQuestionsSpec.chat
    chat.approve("call_later").should be(chat)
  end

  it "keeps the turn ending when a tool halts on a declined question, with the note after its result" do
    calls = ChatSpec.script(ChatPendingQuestionsSpec.calls("pick_seat"), ChatPendingQuestionsSpec.answer)
    chat = ChatPendingQuestionsSpec.chat
    chat.with_tools(ChatPendingQuestionsSpec::HaltingSeat).ask("Go")

    chat.pending_questions.first.decline("At the gate")
    chat.complete

    ChatPendingQuestionsSpec.results(chat).should eq(["No seat chosen.\n\nThe user declined: At the gate"])
    calls.size.should eq(1)
  end

  it "keeps the files a tool returns after a declined question, with the note after its text" do
    ChatSpec.script(ChatPendingQuestionsSpec.calls("pick_seat"), ChatPendingQuestionsSpec.answer)
    chat = ChatPendingQuestionsSpec.chat
    chat.with_tools(ChatPendingQuestionsSpec::FilingSeat).ask("Go")

    chat.pending_questions.first.decline("At the gate")
    chat.complete

    result = chat.messages.find!(&.tool_result?)
    result.content.should eq("Your boarding pass\n\nThe user declined: At the gate")
    result.attachments.map(&.filename).should eq(["pass.txt"])
  end

  it "sends the model a Hash it declines an approval with as the whole result" do
    ChatSpec.script
    chat = ChatPendingQuestionsSpec.chat
    ChatPendingQuestionsSpec.ask_for(chat, "issue_refund")

    chat.decline(chat.pending_questions.first, {error: "Denied", reason: "Wrong account"})
    chat.complete

    ChatPendingQuestionsSpec.runs.should be_empty
    ChatPendingQuestionsSpec.results(chat).should eq([%({"error":"Denied","reason":"Wrong account"})])
  end

  it "adds a Hash a question is declined with to the result of its tool" do
    ChatSpec.script
    chat = ChatPendingQuestionsSpec.chat
    ChatPendingQuestionsSpec.ask_for(chat, "pick_seat")

    chat.pending_questions.first.decline({reason: "Choosing at the gate"})
    chat.complete

    ChatPendingQuestionsSpec.results(chat).should eq([%(Seat \n\nThe user declined: {"reason":"Choosing at the gate"})])
  end

  it "takes an empty Hash as no note" do
    ChatSpec.script
    chat = ChatPendingQuestionsSpec.chat
    ChatPendingQuestionsSpec.ask_for(chat, "issue_refund")

    chat.pending_questions.first.decline({} of String => String)
    chat.complete

    ChatPendingQuestionsSpec.results(chat).should eq([%({"error":"The user denied the issue_refund tool call."})])
  end

  it "takes a blank note as no note" do
    ChatSpec.script
    chat = ChatPendingQuestionsSpec.chat
    ChatPendingQuestionsSpec.ask_for(chat, "issue_refund")

    chat.pending_questions.first.decline(" ")
    chat.complete

    ChatPendingQuestionsSpec.results(chat).should eq([%({"error":"The user denied the issue_refund tool call."})])
  end

  it "says no with decline alone" do
    ChatSpec.script
    ChatPendingQuestionsSpec.chat.responds_to?(:deny).should be_false
    CrystalLLM::Question.new("ask_0", {} of String => JSON::Any).responds_to?(:deny).should be_false
    ChatPendingQuestionsSpec::PlainAgent.new(chat: ChatPendingQuestionsSpec.chat).responds_to?(:deny).should be_false
  end

  it "remembers an approval for the rest of the chat" do
    ChatSpec.script(ChatPendingQuestionsSpec.calls("issue_refund"), ChatPendingQuestionsSpec.answer,
      ChatPendingQuestionsSpec.calls("issue_refund"), ChatPendingQuestionsSpec.answer)
    chat = ChatPendingQuestionsSpec.chat
    chat.with_tools(ChatPendingQuestionsSpec::IssueRefund).ask("Refund it")

    chat.pending_questions.first.approve(remember: true)
    chat.complete
    chat.ask("And again")

    chat.pending_questions.should be_empty
    ChatPendingQuestionsSpec.runs.should eq(%w[40 40])
  end

  it "approves an approval it answers, and denies one it declines" do
    ChatSpec.script
    chat = ChatPendingQuestionsSpec.chat
    ChatPendingQuestionsSpec.ask_for(chat, "issue_refund", "issue_refund")
    first, second = chat.pending_questions

    chat.answer(first)
    chat.decline(second.id)
    chat.complete

    ChatPendingQuestionsSpec.runs.should eq(["40"])
    results = ChatPendingQuestionsSpec.results(chat)
    results.size.should eq(2)
    results.should contain("Refunded 40")
    results.any? { |result| result.to_s.includes?("denied") }.should be_true
  end

  it "refuses an answer to an approval, and takes a blank one as none" do
    ChatSpec.script
    chat = ChatPendingQuestionsSpec.chat
    ChatPendingQuestionsSpec.ask_for(chat, "issue_refund")
    question = chat.pending_questions.first

    expect_raises(ArgumentError, /takes no answer/) { question.answer("yes") }

    chat.answer(question.id, "")
    chat.complete

    ChatPendingQuestionsSpec.runs.should eq(["40"])
  end

  it "takes the parameters a form sends for several fields, by question id" do
    ChatSpec.script(ChatPendingQuestionsSpec.calls("profile"), ChatPendingQuestionsSpec.answer)
    chat = ChatPendingQuestionsSpec.chat
    chat.with_tools(ChatPendingQuestionsSpec::Profile).ask("Book")

    # A Hash is taken as it is: the Rails form's unpermitted "admin" is left out.
    form = {"name" => "Ada", "age" => "36"}
    chat.answer(chat.pending_questions.first.id, form).complete

    ChatPendingQuestionsSpec.results(chat).should eq([{"name" => JSON::Any.new("Ada"), "age" => JSON::Any.new(36_i64)}.inspect])
  end

  it "lists approvals and questions together, in the order the model made the calls" do
    ChatSpec.script
    chat = ChatPendingQuestionsSpec.chat
    ChatPendingQuestionsSpec.ask_for(chat, "pick_seat", "issue_refund")

    chat.pending_questions.map { |question| {question.tool_call.try(&.name), question.approval?} }
      .should eq([{"pick_seat", false}, {"issue_refund", true}])

    chat.pending_questions.each { |question| question.approval? ? question.approve : question.answer("aisle") }
    chat.complete

    ChatPendingQuestionsSpec.results(chat).should eq(["Seat aisle", "Refunded 41"])
  end

  it "approves and declines by question as well as by tool call" do
    ChatSpec.script
    chat = ChatPendingQuestionsSpec.chat
    ChatPendingQuestionsSpec.ask_for(chat, "issue_refund", "issue_refund", "issue_refund")
    first, second, third = chat.pending_questions

    chat.approve(first)
    chat.decline(second)
    chat.decline(third.tool_call.not_nil!)
    chat.complete

    ChatPendingQuestionsSpec.runs.should eq(["40"])
  end

  it "refuses to approve a question that is not an approval" do
    ChatSpec.script
    chat = ChatPendingQuestionsSpec.chat
    ChatPendingQuestionsSpec.ask_for(chat, "pick_seat")

    expect_raises(ArgumentError, /answer it instead/) { chat.approve(chat.pending_questions.first) }
  end

  it "changes nothing for a question already answered, or one whose call finished" do
    ChatSpec.script
    chat = ChatPendingQuestionsSpec.chat
    ChatPendingQuestionsSpec.ask_for(chat, "pick_seat")
    question = chat.pending_questions.first

    chat.answer(question.id, "window")
    chat.answer(question.id, "aisle")
    chat.complete
    chat.answer(question.id, "aisle").decline(question)

    ChatPendingQuestionsSpec.results(chat).should eq(["Seat window"])
  end

  it "refuses a question id it does not know" do
    ChatSpec.script
    chat = ChatPendingQuestionsSpec.chat
    ChatPendingQuestionsSpec.ask_for(chat, "pick_seat")

    expect_raises(ArgumentError, /Unknown question/) { chat.answer("call_9/abc", "window") }
  end

  it "marks the question it was given as answered or declined" do
    ChatSpec.script
    chat = ChatPendingQuestionsSpec.chat
    ChatPendingQuestionsSpec.ask_for(chat, "pick_seat", "pick_seat")
    answered, declined = chat.pending_questions

    chat.answer(answered, "window")
    chat.decline(declined)

    answered.response.should eq({"action" => "accept", "content" => {"answer" => "window"}})
    declined.response.should eq({"action" => "decline"})
  end

  it "keeps the first decision when two threads answer and decline one approval at once" do
    ChatSpec.script
    chat = ChatPendingQuestionsSpec::HoldingChat.new(model: "scripted-1")
    ChatPendingQuestionsSpec.ask_for(chat, "issue_refund")
    declined, approved = Array.new(2) { chat.pending_questions.first }

    ChatPendingQuestionsSpec.race(chat.paused, chat.resume, -> { declined.decline; nil }, -> { approved.answer; nil })
    chat.complete

    ChatPendingQuestionsSpec.runs.should be_empty
    [declined, approved].map(&.answered?).should eq([true, false])
  end

  it "keeps both answers when two threads answer the questions of one call at once" do
    ChatSpec.script
    chat = ChatPendingQuestionsSpec.chat
    ChatPendingQuestionsSpec.ask_two_at_once(chat)
    environment, region = chat.pending_questions
    paused = Channel(Nil).new(1)
    resume = Channel(Nil).new(1)
    CrystalLLM::Question.before_answered_input = ->(question : CrystalLLM::Question) do
      if question.id == environment.id
        paused.send(nil)
        resume.receive
      end
    end

    ChatPendingQuestionsSpec.race(paused, resume, -> { chat.answer(environment, "staging"); nil },
      -> { chat.answer(region, "eu"); nil })

    chat.pending_questions.should be_empty
  ensure
    CrystalLLM::Question.before_answered_input = nil
  end

  it "answers one of the questions a call asks at once, and leaves the others waiting" do
    ChatSpec.script
    chat = ChatPendingQuestionsSpec.chat
    ChatPendingQuestionsSpec.ask_two_at_once(chat)

    chat.pending_questions.first.answer("staging")

    chat.pending_questions.map(&.message).should eq(["Which region?"])
  end

  it "reads an approval in one line" do
    ChatSpec.script
    chat = ChatPendingQuestionsSpec.chat
    ChatPendingQuestionsSpec.ask_for(chat, "issue_refund")

    chat.pending_questions.first.inspect
      .should match(/\A#<CrystalLLM::Question id: "[^"]+", approval: true, tool_call: "issue_refund">\z/)
  end

  it "lists nothing once every call has a result" do
    ChatSpec.script
    chat = ChatPendingQuestionsSpec.chat
    ChatPendingQuestionsSpec.ask_for(chat, "pick_seat")
    chat.pending_questions.first.answer("aisle")
    chat.complete

    chat.pending_questions.should eq([] of CrystalLLM::Question)
    (chat.waiting? && (chat.pending_questions.any? || chat.pending_tasks.any?(&.input_required?))).should be_false
  end

  it "is delegated by agents" do
    ChatSpec.script
    chat = ChatPendingQuestionsSpec.chat
    response = ChatPendingQuestionsSpec.ask_for(chat, "issue_refund")

    ChatPendingQuestionsSpec::PlainAgent.new(chat: chat).pending_questions.map(&.id)
      .should eq([response.tool_calls.first.id])
  end
end
