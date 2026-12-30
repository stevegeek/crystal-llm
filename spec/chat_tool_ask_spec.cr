# ported from spec/ruby_llm/tool_ask_spec.rb @ ruby_llm 2.3.0: the examples
# that ask through a chat (spec/tool_ask_spec.cr has those that need none,
# and the Tool-level forms of these). ruby_llm stubs `provider.complete`;
# these examples script the provider instead. A tool reads what an example
# changes from class properties, and Strings cannot change in place, so
# "asks again when the tool changed the text it asked with in place"
# replaces the text. "keeps a server question as the same object, under its
# old names" needs no chat and is in spec/tool_ask_spec.cr.

require "./spec_helper"
require "./support/chat_helpers"

module ChatToolAskSpec
  class_property runs = [] of String
  class_property wording = "Delete every card?"
  class_property choices = %w[yes no]
  class_property seats = %w[window aisle]
  class_property? draft_present = true
  class_property? fields = false
  class_property visits = [] of String

  def self.reset : Nil
    @@runs = [] of String
    @@wording = "Delete every card?"
    @@choices = %w[yes no]
    @@seats = %w[window aisle]
    @@draft_present = true
    @@fields = false
    @@visits = [] of String
  end

  class BookFlight < CrystalLLM::Tool
    description "Books a flight"
    parameter :destination

    def self.tool_name : String
      "book_flight"
    end

    def execute(destination : String)
      ChatToolAskSpec.runs << destination
      seat = ask("Window or aisle?", choices: %w[window aisle]) || return "No seat chosen"
      "Booked a #{seat} seat to #{destination}"
    end
  end

  class Deploy < CrystalLLM::Tool
    description "Deploy after asking"

    def self.tool_name : String
      "deploy"
    end

    def execute
      target = ask("Where?", choices: %w[staging production])
      CrystalLLM::Task.new(status: :input_required, data: {"target" => target})
    end

    def resume(task : CrystalLLM::Task, arguments : Hash(String, JSON::Any))
      "Deployed to #{task.data["target"]}"
    end
  end

  abstract class Survey < CrystalLLM::Tool
    description "Asks the person"

    def self.tool_name : String
      "survey"
    end
  end

  class FreeText < Survey
    def execute
      "Hello, #{ask("What is your name?")}"
    end
  end

  class Passenger < Survey
    def execute
      passenger = ask("Who is flying?") do
        string :name, description: "As on the passport"
        integer :age, required: false
      end
      passenger.inspect
    end
  end

  class SeatCount < Survey
    def execute
      values = ask("How many seats?") { array :seats, of: :integer }
      "Seats #{values.not_nil!["seats"].as_a.sum(&.as_i)}"
    end
  end

  class Connect < Survey
    def execute
      ask("Connect your calendar", url: "https://example.com/connect") ? "Connected" : "Not connected"
    end
  end

  class Budget < Survey
    def execute
      values = ask("What is your budget?") { number :budget }
      "Budget #{values.not_nil!["budget"]}"
    end
  end

  class Cards < Survey
    def execute
      "Card #{ask("Which card?", choices: {17 => "River bank", "42" => :"Money bank"})}"
    end
  end

  class UntitledCard < Survey
    def execute
      ask("Which card?", choices: {"17" => "River bank", "42" => nil})
    end
  end

  class TwoQuestions < Survey
    def execute
      "#{ask("Name?")} likes #{ask("Color?", choices: %w[red blue])}"
    end
  end

  class TwoFreeQuestions < Survey
    def execute
      "#{ask("Name?")} likes #{ask("Color?")}"
    end
  end

  class Inner < CrystalLLM::Tool
    description "Asks its own question"

    def self.tool_name : String
      "inner"
    end

    def execute
      ask("Inner?")
      "Inner answered"
    end
  end

  class Outer < Survey
    def execute
      name = ask("Name?")
      inner_result = begin
        CrystalLLM::Tool.split_result(Inner.new.call)[0]
      rescue error : CrystalLLM::InputRequiredError
        "Inner asked #{error.requests.join(&.message.to_s)}"
      end
      "#{name} likes #{ask("Color?")}. #{inner_result}"
    end
  end

  class SkippedQuestion < Survey
    def execute
      keep = ChatToolAskSpec.draft_present? ? ask("Keep the draft?", choices: %w[yes no]) : nil
      wipe = ask("Delete every card?", choices: %w[yes no])
      "keep: #{keep.inspect}, wipe: #{wipe.inspect}"
    end
  end

  class ChangingChoices < Survey
    def execute
      "Seat #{ask("Which seat?", choices: ChatToolAskSpec.seats)}"
    end
  end

  class ChangingMessage < Survey
    def execute
      ask(ChatToolAskSpec.wording, choices: ChatToolAskSpec.choices).inspect
    end
  end

  class FieldsOrChoice < Survey
    def execute
      if ChatToolAskSpec.fields?
        ask("Which seat?") { string :row }.inspect
      else
        ask("Which seat?", choices: %w[window aisle]).inspect
      end
    end
  end

  class ChangingWording < Survey
    def execute
      "#{ask("Name?")} likes #{ask(ChatToolAskSpec.wording)} and #{ask("Food?")}"
    end
  end

  class ChangingExpress < Survey
    def execute
      "express: #{ask(ChatToolAskSpec.wording).inspect}"
    end
  end

  class ChangingSecond < Survey
    def execute
      "#{ask("Name?").inspect} likes #{ask(ChatToolAskSpec.wording)}"
    end
  end

  class Ship < CrystalLLM::Tool
    class_property? checked = false
    description "Ships an order"

    def self.tool_name : String
      "ship"
    end

    def execute
      ask("Use express?", choices: %w[yes no])
      CrystalLLM::Task.new
    end

    def resume(task : CrystalLLM::Task, arguments : Hash(String, JSON::Any))
      return "Shipped" if Ship.checked?

      Ship.checked = true
      task
    end
  end

  class ShipTo < Ship
    def resume(task : CrystalLLM::Task, arguments : Hash(String, JSON::Any))
      "Shipped to #{ask("Which address?")}"
    end
  end

  class Rounds < Survey
    def execute
      CrystalLLM::Task.new(data: {round: 1})
    end

    def resume(task : CrystalLLM::Task, arguments : Hash(String, JSON::Any))
      name = ask("Name?")
      destination = ask(ChatToolAskSpec.wording)
      return CrystalLLM::Task.new(data: {round: 2}) if task.data["round"] == 1

      "#{name}: #{destination}"
    end
  end

  class Revisit < Survey
    def execute
      ChatToolAskSpec.visits << "https://example.com/connect?state=#{ChatToolAskSpec.visits.size}"
      ask("Connect your calendar", url: ChatToolAskSpec.visits.last) ? "Connected" : "Not connected"
    end
  end

  def self.tool_call(name : String, arguments = {} of String => JSON::Any) : CrystalLLM::Message
    CrystalLLM::Message.new(role: :assistant, content: "",
      tool_calls: [CrystalLLM::ToolCall.new(id: "call_1", name: name, arguments: arguments)])
  end

  def self.answer : CrystalLLM::Message
    CrystalLLM::Message.new(role: :assistant, content: "Done", model: "scripted-1", input_tokens: 1,
      output_tokens: 1)
  end

  def self.result(chat : CrystalLLM::Chat) : String?
    chat.messages.find { |message| message.role == "tool" }.try(&.content)
  end

  def self.asking(tool : T.class, arguments = {} of String => JSON::Any) : CrystalLLM::Chat forall T
    ChatSpec.script(tool_call(tool.tool_name, arguments), answer)
    chat = ChatSpec.scripted_chat
    chat.with_tools(tool).ask("Go")
    chat
  end

  def self.lisbon : Hash(String, JSON::Any)
    {"destination" => JSON::Any.new("Lisbon")}
  end
end

describe CrystalLLM::Tool do
  before_each { ChatToolAskSpec.reset }

  it "pauses the call on its question, and runs it again with the answer" do
    chat = ChatToolAskSpec.asking(ChatToolAskSpec::BookFlight, ChatToolAskSpec.lisbon)

    chat.waiting?.should be_true
    chat.pending_questions.size.should eq(1)
    question = chat.pending_questions.first
    question.message.should eq("Window or aisle?")
    question.url.should be_nil
    question.tool_call.try(&.name).should eq("book_flight")
    question.fields.size.should eq(1)
    question.fields.first.choices.should eq(%w[window aisle])
    question.fields.first.required?.should be_true
    question.approval?.should be_false

    question.answer "aisle"
    chat.complete

    ChatToolAskSpec.result(chat).should eq("Booked a aisle seat to Lisbon")
    ChatToolAskSpec.runs.should eq(%w[Lisbon Lisbon])
    chat.pending_questions.should be_empty
  end

  it "returns nil for a declined question" do
    chat = ChatToolAskSpec.asking(ChatToolAskSpec::BookFlight, ChatToolAskSpec.lisbon)

    chat.pending_questions.first.decline
    chat.complete

    ChatToolAskSpec.result(chat).should eq("No seat chosen")
  end

  it "closes the call that waits for an answer when the chat is cancelled" do
    chat = ChatToolAskSpec.asking(ChatToolAskSpec::BookFlight, ChatToolAskSpec.lisbon)
    chat.cancel

    expect_raises(CrystalLLM::CancelledError) { chat.complete }
    chat.waiting?.should be_false
    chat.ask("Never mind").content.should eq("Done")
  end

  it "refuses a choice it did not offer" do
    chat = ChatToolAskSpec.asking(ChatToolAskSpec::BookFlight, ChatToolAskSpec.lisbon)

    expect_raises(ArgumentError, /"middle" is not one of the choices/) { chat.pending_questions.first.answer("middle") }
    chat.pending_questions.first.answered?.should be_false
  end

  it "asks for free text" do
    chat = ChatToolAskSpec.asking(ChatToolAskSpec::FreeText)

    question = chat.pending_questions.first
    question.fields.size.should eq(1)
    question.fields.first.type.should eq("string")
    question.fields.first.choices.should be_nil
    question.fields.first.required?.should be_true

    question.answer "Ada"
    chat.complete

    ChatToolAskSpec.result(chat).should eq("Hello, Ada")
  end

  it "asks for the fields a block declares, and returns their values by name" do
    chat = ChatToolAskSpec.asking(ChatToolAskSpec::Passenger)

    question = chat.pending_questions.first
    question.fields.map(&.name).should eq(%w[name age])

    question.answer(name: "Ada", age: "36")
    chat.complete

    ChatToolAskSpec.result(chat).should eq({"name" => JSON::Any.new("Ada"), "age" => JSON::Any.new(36_i64)}.inspect)
  end

  it "keeps a list question pending until its items have the declared type" do
    chat = ChatToolAskSpec.asking(ChatToolAskSpec::SeatCount)
    question = chat.pending_questions.first

    expect_raises(ArgumentError, /takes a whole number/) { question.answer(seats: %w[2 bad]) }
    chat.pending_questions.map(&.id).should eq([question.id])

    question.answer(seats: %w[2 3])
    chat.complete

    ChatToolAskSpec.result(chat).should eq("Seats 5")
    chat.pending_questions.should be_empty
  end

  it "asks the person to visit a page, and returns true once they say they did" do
    chat = ChatToolAskSpec.asking(ChatToolAskSpec::Connect)

    question = chat.pending_questions.first
    question.url.should eq("https://example.com/connect")
    question.url?.should be_true
    question.fields.should be_empty

    question.answer
    chat.complete

    ChatToolAskSpec.result(chat).should eq("Connected")
  end

  it "keeps a numeric question pending when form text overflows" do
    chat = ChatToolAskSpec.asking(ChatToolAskSpec::Budget)
    question = chat.pending_questions.first

    expect_raises(ArgumentError, /takes a number/) { chat.answer(question.id, budget: "1e309") }
    chat.pending_questions.map(&.id).should eq([question.id])

    question.answer(budget: "149.5")
    chat.complete

    ChatToolAskSpec.result(chat).should eq("Budget 149.5")
    chat.pending_questions.should be_empty
  end

  it "returns nil for a page the person declines to visit" do
    chat = ChatToolAskSpec.asking(ChatToolAskSpec::Connect)

    chat.pending_questions.first.decline
    chat.complete

    ChatToolAskSpec.result(chat).should eq("Not connected")
  end

  it "offers choices under their titles, and returns the value of the one picked" do
    chat = ChatToolAskSpec.asking(ChatToolAskSpec::Cards)

    question = chat.pending_questions.first
    field = question.fields.first
    field.type.should eq("string")
    field.choices.should eq(%w[17 42])
    field.choice_titles.should eq({"17" => "River bank", "42" => "Money bank"})
    expect_raises(ArgumentError, /"Money bank" is not one of the choices: 17 or 42/) { question.answer("Money bank") }

    question.answer "42"
    chat.complete

    ChatToolAskSpec.result(chat).should eq("Card 42")
  end

  it "offers a choice without a title under its value" do
    chat = ChatToolAskSpec.asking(ChatToolAskSpec::UntitledCard)

    chat.pending_questions.first.fields.first.choice_titles.should eq({"17" => "River bank", "42" => "42"})
  end

  it "asks several questions one after another" do
    chat = ChatToolAskSpec.asking(ChatToolAskSpec::TwoQuestions)
    chat.pending_questions.first.answer("Ada")
    chat.complete

    chat.pending_questions.map(&.message).should eq(["Color?"])

    chat.pending_questions.first.answer("blue")
    chat.complete

    ChatToolAskSpec.result(chat).should eq("Ada likes blue")
  end

  it "gives each question its own id, which the chat answers by" do
    chat = ChatToolAskSpec.asking(ChatToolAskSpec::TwoFreeQuestions)
    first = chat.pending_questions.first
    chat.answer(first.id, "Ada").complete
    second = chat.pending_questions.first

    second.id.should_not eq(first.id)
    [first.id, second.id].all?(&.starts_with?("#{first.tool_call.try(&.id)}/")).should be_true

    chat.answer(second.id, "blue").complete

    ChatToolAskSpec.result(chat).should eq("Ada likes blue")
  end

  it "keeps the questions of a tool it calls apart from its own" do
    chat = ChatToolAskSpec.asking(ChatToolAskSpec::Outer)

    chat.pending_questions.first.answer("Ada")
    chat.complete

    chat.pending_questions.map(&.message).should eq(["Color?"])

    chat.pending_questions.first.answer("blue")
    chat.complete

    ChatToolAskSpec.result(chat).should eq("Ada likes blue. Inner asked Inner?")
  end

  describe "an answer given to another question" do
    it "asks a question again when a run skips the one answered in its place" do
      chat = ChatToolAskSpec.asking(ChatToolAskSpec::SkippedQuestion)
      chat.pending_questions.first.answer("yes")
      chat.complete
      chat.pending_questions.first.answer("no")
      ChatToolAskSpec.draft_present = false
      chat.complete

      ChatToolAskSpec.result(chat).should be_nil
      chat.pending_questions.map(&.message).should eq(["Delete every card?"])

      chat.pending_questions.first.answer("no")
      chat.complete

      ChatToolAskSpec.result(chat).should eq(%(keep: nil, wipe: "no"))
    end

    it "asks again when the choices changed while the person decided" do
      chat = ChatToolAskSpec.asking(ChatToolAskSpec::ChangingChoices)
      first = chat.pending_questions.first
      first.answer("aisle")
      ChatToolAskSpec.seats = %w[front back]
      chat.complete

      ChatToolAskSpec.result(chat).should be_nil
      question = chat.pending_questions.first
      question.fields.first.choices.should eq(%w[front back])
      question.id.should_not eq(first.id)

      chat.answer(question.id, "back").complete

      ChatToolAskSpec.result(chat).should eq("Seat back")
    end

    it "asks again when another message takes the place" do
      chat = ChatToolAskSpec.asking(ChatToolAskSpec::ChangingMessage)
      chat.pending_questions.first.answer("yes")
      ChatToolAskSpec.wording = "Delete every card in the deck?"
      chat.complete

      chat.pending_questions.map(&.message).should eq(["Delete every card in the deck?"])
    end

    it "asks again when the tool changed the text it asked with in place" do
      chat = ChatToolAskSpec.asking(ChatToolAskSpec::ChangingMessage)
      chat.pending_questions.first.answer("yes")
      ChatToolAskSpec.wording = "Delete every deck?"
      ChatToolAskSpec.choices = %w[all no]
      chat.complete

      question = chat.pending_questions.first
      question.message.should eq("Delete every deck?")
      question.fields.first.choices.should eq(%w[all no])
    end

    it "asks for fields where a choice was answered" do
      chat = ChatToolAskSpec.asking(ChatToolAskSpec::FieldsOrChoice)
      chat.pending_questions.first.answer("aisle")
      ChatToolAskSpec.fields = true
      chat.complete

      chat.pending_questions.first.fields.map(&.name).should eq(["row"])
    end

    it "asks the questions after a changed one again, keeping the answers before it" do
      ChatToolAskSpec.wording = "Color?"
      chat = ChatToolAskSpec.asking(ChatToolAskSpec::ChangingWording)
      chat.pending_questions.first.answer("Ada")
      chat.complete
      chat.pending_questions.first.answer("blue")
      chat.complete
      ChatToolAskSpec.wording = "Colour?"
      chat.pending_questions.first.answer("figs")
      chat.complete

      chat.pending_questions.map(&.message).should eq(["Colour?"])

      chat.pending_questions.first.answer("green")
      chat.complete

      chat.pending_questions.map(&.message).should eq(["Food?"])

      chat.pending_questions.first.answer("pears")
      chat.complete

      ChatToolAskSpec.result(chat).should eq("Ada likes green and pears")
    end

    it "keeps a declined question declined when the question is the same" do
      chat = ChatToolAskSpec.asking(ChatToolAskSpec::BookFlight, ChatToolAskSpec.lisbon)
      chat.pending_questions.first.decline("Later")
      chat.complete

      ChatToolAskSpec.result(chat).to_s.should start_with("No seat chosen")
    end

    it "drops the note of a declined question the tool replaced" do
      ChatToolAskSpec.wording = "Express?"
      chat = ChatToolAskSpec.asking(ChatToolAskSpec::ChangingExpress)
      chat.pending_questions.first.decline("too expensive")
      ChatToolAskSpec.wording = "Express for free?"
      chat.complete
      chat.pending_questions.first.answer("yes")
      chat.complete

      ChatToolAskSpec.result(chat).should eq(%(express: "yes"))
    end

    it "keeps the note of a declined question before a changed one" do
      ChatToolAskSpec.wording = "Color?"
      chat = ChatToolAskSpec.asking(ChatToolAskSpec::ChangingSecond)
      chat.pending_questions.first.decline("private")
      chat.complete
      chat.pending_questions.first.decline("no idea")
      ChatToolAskSpec.wording = "Colour?"
      chat.complete
      chat.pending_questions.first.answer("green")
      chat.complete

      ChatToolAskSpec.result(chat).should eq("nil likes green\n\nThe user declined: private")
    end

    it "takes a page to visit as the same question under a new address" do
      chat = ChatToolAskSpec.asking(ChatToolAskSpec::Revisit)
      chat.pending_questions.first.answer
      chat.complete

      ChatToolAskSpec.result(chat).should eq("Connected")
    end
  end

  it "keeps the note of a declined question for the result of the task it goes on to" do
    ChatToolAskSpec::Ship.checked = false
    chat = ChatToolAskSpec.asking(ChatToolAskSpec::Ship)

    chat.pending_questions.first.decline("too expensive")
    3.times { chat.complete }

    ChatToolAskSpec.result(chat).should eq("Shipped\n\nThe user declined: too expensive")
  end

  it "keeps the note of a declined question when the task it goes on to asks again" do
    chat = ChatToolAskSpec.asking(ChatToolAskSpec::ShipTo)
    chat.pending_questions.first.decline("too expensive")
    2.times { chat.complete }

    chat.pending_questions.map(&.message).should eq(["Which address?"])

    chat.pending_questions.first.answer("Home")
    chat.complete

    ChatToolAskSpec.result(chat).should eq("Shipped to Home\n\nThe user declined: too expensive")
  end

  it "matches questions within the current task poll and starts fresh on its next poll" do
    ChatToolAskSpec.wording = "Where?"
    chat = ChatToolAskSpec.asking(ChatToolAskSpec::Rounds)
    chat.complete
    chat.pending_questions.first.answer("Ada")
    chat.complete
    chat.pending_questions.first.decline("private")
    ChatToolAskSpec.wording = "Which city?"
    chat.complete
    chat.pending_questions.map(&.message).should eq(["Which city?"])
    chat.pending_questions.first.answer("Oslo")
    chat.complete

    chat.pending_tasks.map(&.data).should eq([{"round" => JSON::Any.new(2_i64)}])
    chat.complete
    chat.pending_questions.map(&.message).should eq(["Name?"])
    chat.pending_questions.first.answer("Ben")
    chat.complete
    chat.pending_questions.first.answer("Lima")
    chat.complete
    ChatToolAskSpec.result(chat).should eq("Ben: Lima")
  end

  it "pauses on a task after its question, and resumes the task" do
    chat = ChatToolAskSpec.asking(ChatToolAskSpec::Deploy)

    chat.pending_questions.size.should eq(1)
    chat.pending_questions.first.answer("staging")
    chat.complete

    (chat.waiting? && chat.pending_tasks.any?).should be_true
    chat.pending_tasks.size.should eq(1)
    chat.pending_tasks.first.data.should eq({"target" => JSON::Any.new("staging")})

    chat.complete

    ChatToolAskSpec.result(chat).should eq("Deployed to staging")
  end
end
