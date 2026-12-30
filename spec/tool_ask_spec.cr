# ported from spec/ruby_llm/tool_ask_spec.rb @ ruby_llm 2.3.0: the examples
# that need no chat, and the Tool-level forms of those that ask through one.
# ruby_llm specifies Tool#ask through a chat; spec/chat_tool_ask_spec.cr has
# those examples as upstream runs them. Here `ToolRunner` runs, pauses, and
# resumes the tool the way a chat does, so each check sits next to the tool
# without a provider in between.

require "./spec_helper"
require "./support/tool_helpers"

module ToolAskSpec
  class_property runs = [] of String
  class_property wording = "Color?"
  class_property seats = %w[window aisle]
  class_property? draft_present = true
  class_property? fields = false
  class_property visits = [] of String

  class BookFlight < CrystalLLM::Tool
    description "Books a flight"
    parameter :destination

    def execute(destination : String)
      ToolAskSpec.runs << destination
      seat = ask("Window or aisle?", choices: %w[window aisle]) || return "No seat chosen"
      "Booked a #{seat} seat to #{destination}"
    end
  end

  class FreeText < CrystalLLM::Tool
    def execute
      "Hello, #{ask("What is your name?")}"
    end
  end

  class Passenger < CrystalLLM::Tool
    def execute
      passenger = ask("Who is flying?") do
        string :name, description: "As on the passport"
        integer :age, required: false
      end
      passenger.to_json
    end
  end

  class Traveller < CrystalLLM::Tool
    def execute
      ask("Who is flying?") do
        string :name
        integer :age, required: false
      end.to_json
    end
  end

  class SeatCount < CrystalLLM::Tool
    def execute
      values = ask("How many seats?") { array :seats, of: :integer } || return "None"
      "Seats #{values["seats"].as_a.sum(&.as_i)}"
    end
  end

  class Budget < CrystalLLM::Tool
    def execute
      values = ask("What is your budget?") { number :budget } || return "None"
      "Budget #{values["budget"]}"
    end
  end

  class Connect < CrystalLLM::Tool
    def execute
      ask("Connect your calendar", url: "https://example.com/connect") ? "Connected" : "Not connected"
    end
  end

  class Revisit < CrystalLLM::Tool
    def execute
      ToolAskSpec.visits << "https://example.com/connect?state=#{ToolAskSpec.visits.size}"
      ask("Connect your calendar", url: ToolAskSpec.visits.last) ? "Connected" : "Not connected"
    end
  end

  class Cards < CrystalLLM::Tool
    def execute
      "Card #{ask("Which card?", choices: {17 => "River bank", "42" => :"Money bank"})}"
    end
  end

  class UntitledCard < CrystalLLM::Tool
    def execute
      ask("Which card?", choices: {"17" => "River bank", "42" => nil})
    end
  end

  class NoChoices < CrystalLLM::Tool
    def execute(titled : Bool)
      titled ? ask("Pick one", choices: {} of String => String) : ask("Pick one", choices: [] of String)
    end
  end

  class RepeatedChoices < CrystalLLM::Tool
    def execute
      ask("Pick one", choices: {:a => "First", :b => "Other", "a" => "Second"})
    end
  end

  class TwoQuestions < CrystalLLM::Tool
    def execute
      "#{ask("Name?")} likes #{ask("Color?", choices: %w[red blue])}"
    end
  end

  class Inner < CrystalLLM::Tool
    description "Asks its own question"

    def execute
      ask("Inner?")
      "Inner answered"
    end
  end

  class Outer < CrystalLLM::Tool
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

  class PageAndChoices < CrystalLLM::Tool
    def execute
      ask("Connect", url: "https://example.com", choices: %w[yes no]).to_s
    end
  end

  class FormAndChoices < CrystalLLM::Tool
    def execute
      ask("Who?", choices: %w[a b]) { string :name }.to_json
    end
  end

  class SkippedQuestion < CrystalLLM::Tool
    def execute
      keep = ToolAskSpec.draft_present? ? ask("Keep the draft?", choices: %w[yes no]) : nil
      wipe = ask("Delete every card?", choices: %w[yes no])
      "keep: #{keep.inspect}, wipe: #{wipe.inspect}"
    end
  end

  class ChangingChoices < CrystalLLM::Tool
    def execute
      "Seat #{ask("Which seat?", choices: ToolAskSpec.seats)}"
    end
  end

  class ChangingWording < CrystalLLM::Tool
    def execute
      "#{ask("Name?")} likes #{ask(ToolAskSpec.wording)} and #{ask("Food?")}"
    end
  end

  class FieldsOrChoice < CrystalLLM::Tool
    def execute
      if ToolAskSpec.fields?
        ask("Which seat?") { string :row }.to_json
      else
        ask("Which seat?", choices: %w[window aisle]).to_s
      end
    end
  end

  def self.reset : Nil
    @@runs = [] of String
    @@wording = "Color?"
    @@seats = %w[window aisle]
    @@draft_present = true
    @@fields = false
    @@visits = [] of String
  end
end

describe CrystalLLM::Tool do
  before_each { ToolAskSpec.reset }

  describe "#ask" do
    it "pauses the call on its question, and runs it again with the answer" do
      runner = ToolRunner.run(ToolAskSpec::BookFlight.new, destination: "Lisbon")

      runner.finished?.should be_false
      question = runner.pending_question
      question.message.should eq("Window or aisle?")
      question.url.should be_nil
      question.fields.size.should eq(1)
      question.fields.first.choices.should eq(%w[window aisle])
      question.fields.first.required?.should be_true
      question.approval?.should be_false

      runner.answer("aisle")

      runner.result.should eq("Booked a aisle seat to Lisbon")
      ToolAskSpec.runs.should eq(%w[Lisbon Lisbon])
      runner.pending_questions.should be_empty
    end

    it "returns nil for a declined question" do
      runner = ToolRunner.run(ToolAskSpec::BookFlight.new, destination: "Lisbon")

      runner.decline

      runner.result.should eq("No seat chosen")
    end

    it "refuses a choice it did not offer" do
      runner = ToolRunner.run(ToolAskSpec::BookFlight.new, destination: "Lisbon")

      expect_raises(ArgumentError, /"middle" is not one of the choices/) { runner.answer("middle") }
      runner.pending_question.answered?.should be_false
    end

    it "asks for free text" do
      runner = ToolRunner.run(ToolAskSpec::FreeText.new)

      field = runner.pending_question.fields.first
      field.type.should eq("string")
      field.choices.should be_nil
      field.required?.should be_true

      runner.answer("Ada")

      runner.result.should eq("Hello, Ada")
    end

    it "asks for the fields a block declares, and returns their values by name" do
      runner = ToolRunner.run(ToolAskSpec::Passenger.new)

      runner.pending_question.fields.map(&.name).should eq(%w[name age])

      runner.answer(name: "Ada", age: "36")

      runner.result.should eq(%({"name":"Ada","age":36}))
    end

    it "keeps a list question pending until its items have the declared type" do
      runner = ToolRunner.run(ToolAskSpec::SeatCount.new)
      question = runner.pending_question

      expect_raises(ArgumentError, /takes a whole number/) { runner.answer(seats: %w[2 bad]) }
      runner.pending_questions.map(&.id).should eq([question.id])

      runner.answer(seats: %w[2 3])

      runner.result.should eq("Seats 5")
      runner.pending_questions.should be_empty
    end

    it "asks the person to visit a page, and returns true once they say they did" do
      runner = ToolRunner.run(ToolAskSpec::Connect.new)

      question = runner.pending_question
      question.url.should eq("https://example.com/connect")
      question.url?.should be_true
      question.fields.should be_empty

      runner.answer

      runner.result.should eq("Connected")
    end

    it "keeps a numeric question pending when form text overflows" do
      runner = ToolRunner.run(ToolAskSpec::Budget.new)
      question = runner.pending_question

      expect_raises(ArgumentError, /takes a number/) { runner.answer(budget: "1e309") }
      runner.pending_questions.map(&.id).should eq([question.id])

      runner.answer(budget: "149.5")

      runner.result.should eq("Budget 149.5")
    end

    it "returns nil for a page the person declines to visit" do
      runner = ToolRunner.run(ToolAskSpec::Connect.new)

      runner.decline

      runner.result.should eq("Not connected")
    end

    it "offers choices under their titles, and returns the value of the one picked" do
      runner = ToolRunner.run(ToolAskSpec::Cards.new)

      field = runner.pending_question.fields.first
      field.type.should eq("string")
      field.choices.should eq(%w[17 42])
      field.choice_titles.should eq({"17" => "River bank", "42" => "Money bank"})
      expect_raises(ArgumentError, /"Money bank" is not one of the choices: 17 or 42/) { runner.answer("Money bank") }

      runner.answer("42")

      runner.result.should eq("Card 42")
    end

    it "offers a choice without a title under its value" do
      runner = ToolRunner.run(ToolAskSpec::UntitledCard.new)

      runner.pending_question.fields.first.choice_titles.should eq({"17" => "River bank", "42" => "42"})
    end

    it "refuses choices with nothing to choose" do
      [true, false].each do |titled|
        expect_raises(ArgumentError, "choices: needs at least one choice.") do
          ToolAskSpec::NoChoices.new.call(titled: titled)
        end
      end
    end

    it "refuses titled choices that share a value" do
      expect_raises(ArgumentError, %(choices: has more than one choice "a".)) { ToolAskSpec::RepeatedChoices.new.call }
    end

    it "asks several questions one after another" do
      runner = ToolRunner.run(ToolAskSpec::TwoQuestions.new)
      runner.answer("Ada")

      runner.pending_questions.map(&.message).should eq(["Color?"])

      runner.answer("blue")

      runner.result.should eq("Ada likes blue")
    end

    it "gives each question its own id" do
      runner = ToolRunner.run(ToolAskSpec::TwoQuestions.new)
      first = runner.pending_question
      runner.answer("Ada")
      second = runner.pending_question

      second.id.should_not eq(first.id)
      second.key.should eq("ask_1")
    end

    it "keeps the questions of a tool it calls apart from its own" do
      runner = ToolRunner.run(ToolAskSpec::Outer.new)

      runner.answer("Ada")

      runner.pending_questions.map(&.message).should eq(["Color?"])

      runner.answer("blue")

      runner.result.should eq("Ada likes blue. Inner asked Inner?")
    end

    it "refuses arguments that ask for two kinds of answer" do
      expect_raises(ArgumentError, /one kind of answer/) { ToolAskSpec::PageAndChoices.new.call }
      expect_raises(ArgumentError, /one kind of answer/) { ToolAskSpec::FormAndChoices.new.call }
    end

    it "raises outside a chat, with the question it asked" do
      error = expect_raises(CrystalLLM::InputRequiredError, /book_flight/) do
        ToolAskSpec::BookFlight.new.call(destination: "Lisbon")
      end

      error.requests.map(&.message).should eq(["Window or aisle?"])
      error.requests.first.should be_a(CrystalLLM::Question)
      error.requests.first.key.should eq("ask_0")
      error.message.should eq("tool_ask_spec--book_flight needs input from the user: Window or aisle?")
    end

    it "reads the answers it is resumed with outside a chat" do
      question = CrystalLLM::Question.asked(0, "Window or aisle?", choices: %w[window aisle])
      answered = question.respond(json_hash(%({"action": "accept", "content": {"answer": "aisle"}})))
      input = {"requests" => JSON::Any.new([JSON::Any.new(answered.to_h)])}

      ToolAskSpec::BookFlight.new.resume_call(input, json_hash(%({"destination": "Lisbon"})), tool_call: nil)
        .should eq("Booked a aisle seat to Lisbon")
    end

    describe "an answer given to another question" do
      it "asks a question again when a run skips the one answered in its place" do
        runner = ToolRunner.run(ToolAskSpec::SkippedQuestion.new)
        runner.answer("yes")
        ToolAskSpec.draft_present = false
        runner.answer("no")

        runner.result.should be_nil
        runner.pending_questions.map(&.message).should eq(["Delete every card?"])

        runner.answer("no")

        runner.result.should eq(%(keep: nil, wipe: "no"))
      end

      it "asks again when the choices changed while the person decided" do
        runner = ToolRunner.run(ToolAskSpec::ChangingChoices.new)
        first = runner.pending_question
        ToolAskSpec.seats = %w[front back]
        runner.answer("aisle")

        runner.result.should be_nil
        question = runner.pending_question
        question.fields.first.choices.should eq(%w[front back])
        question.id.should_not eq(first.id)

        runner.answer("back")

        runner.result.should eq("Seat back")
      end

      it "asks for fields where a choice was answered" do
        runner = ToolRunner.run(ToolAskSpec::FieldsOrChoice.new)
        ToolAskSpec.fields = true
        runner.answer("aisle")

        runner.pending_question.fields.map(&.name).should eq(["row"])
      end

      it "asks the questions after a changed one again, keeping the answers before it" do
        runner = ToolRunner.run(ToolAskSpec::ChangingWording.new)
        runner.answer("Ada")
        runner.answer("blue")
        ToolAskSpec.wording = "Colour?"
        runner.answer("figs")

        runner.pending_questions.map(&.message).should eq(["Colour?"])

        runner.answer("green")

        runner.pending_questions.map(&.message).should eq(["Food?"])

        runner.answer("pears")

        runner.result.should eq("Ada likes green and pears")
      end

      it "keeps a declined question declined when the question is the same" do
        runner = ToolRunner.run(ToolAskSpec::BookFlight.new, destination: "Lisbon")

        runner.decline("Later")

        runner.result.should eq("No seat chosen")
      end

      it "takes a page to visit as the same question under a new address" do
        runner = ToolRunner.run(ToolAskSpec::Revisit.new)

        runner.answer

        runner.result.should eq("Connected")
      end
    end

    it "reads an answer whose question was stored with its keys in another order" do
      schema = CrystalLLM::Tool::SchemaDefinition.new do
        string :name
        integer :age, required: false
      end.json_schema
      question = CrystalLLM::Question.asked(0, "Who is flying?", schema: schema)
      stored = question.respond(json_hash(%({"action": "accept", "content": {"name": "Ada"}}))).to_h
      params = stored["params"].as_h
      params["requestedSchema"] = JSON::Any.new(params["requestedSchema"].as_h.to_a.reverse.to_h)
      stored["params"] = JSON::Any.new(params.to_a.reverse.to_h)
      input = {"requests" => JSON::Any.new([JSON::Any.new(stored)])}

      ToolAskSpec::Traveller.new.resume_call(input, {} of String => JSON::Any, tool_call: nil)
        .should eq(%({"name":"Ada"}))
    end

    it "reads an answer stored before questions were compared, without an id" do
      input = json_hash(<<-JSON)
        {"requests": [{
          "key": "ask_0",
          "params": {"mode": "form", "message": "Window or aisle?",
                     "requestedSchema": {"type": "object",
                                         "properties": {"answer": {"type": "string", "enum": ["window", "aisle"]}},
                                         "required": ["answer"]}},
          "response": {"action": "accept", "content": {"answer": "aisle"}}
        }]}
        JSON

      ToolAskSpec::BookFlight.new.resume_call(input, json_hash(%({"destination": "Lisbon"})), tool_call: nil)
        .should eq("Booked a aisle seat to Lisbon")
    end
  end
end

describe CrystalLLM::InputRequiredError do
  it "lists the unanswered questions, and serializes all of them with the rest of its input" do
    asked = CrystalLLM::Question.asked(0, "Name?").respond(CrystalLLM::Question::ACCEPTED)
    waiting = CrystalLLM::Question.asked(1, "Connect", url: "https://example.com/connect")
    error = CrystalLLM::InputRequiredError.new("server", [asked, waiting],
      json_hash(%({"session": "s-1", "dropped": null})))

    error.message.should eq("server needs input from the user: Connect https://example.com/connect")
    error.requests.should eq([waiting])
    error.to_h["session"].should eq("s-1")
    error.to_h.has_key?("dropped").should be_false
    error.to_h["requests"].as_a.map(&.["key"]).should eq(%w[ask_0 ask_1])
    error.should be_a(CrystalLLM::Error)
  end
end

describe CrystalLLM::MCP::InputRequest do
  # ported from "keeps a server question as the same object, under its old
  # names" of spec/ruby_llm/tool_ask_spec.rb @ ruby_llm 2.2.3.
  it "keeps a server question as the same object, under its old names" do
    CrystalLLM::MCP::InputRequest.should eq(CrystalLLM::Question)
    (CrystalLLM::MCP::InputRequiredError < CrystalLLM::InputRequiredError).should be_true
  end
end
