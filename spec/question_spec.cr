# ported from spec/ruby_llm/question_spec.rb @ ruby_llm 2.3.0

require "./spec_helper"

private def form(properties : String, required = [] of String) : CrystalLLM::Question
  schema = {"properties" => JSON.parse(properties), "required" => CrystalLLM::Support::JSONValue.from(required)}
  CrystalLLM::Question.new("profile",
    {"message" => JSON::Any.new("Your profile"), "requestedSchema" => JSON::Any.new(schema)})
end

private def content(question : CrystalLLM::Question) : JSON::Any
  question.response.not_nil!["content"]
end

# A chat as a question sees one: it records what it is handed.
private class RecordingChat
  include CrystalLLM::Question::Conversation

  getter calls = [] of String

  def answer(question : CrystalLLM::Question, value : JSON::Any?, values : Hash(String, JSON::Any))
    @calls << "answer #{question.id} #{value.to_json} #{values.to_json}"
  end

  def decline(question : CrystalLLM::Question, note : JSON::Any?)
    @calls << "decline #{question.id} #{note.to_json}"
  end

  def approve(question : CrystalLLM::Question, *, remember : Bool, arguments : Hash(String, JSON::Any)?)
    @calls << "approve #{question.id} #{remember}"
  end
end

describe CrystalLLM::Question do
  it "fills in the defaults of the fields an answer leaves out" do
    question = form(<<-JSON)
      {"name": {"type": "string", "default": "John Doe"}, "age": {"type": "integer", "default": 30},
       "verified": {"type": "boolean", "default": false}, "email": {"type": "string"}}
      JSON

    question.answer(age: 31)

    question.response.should eq(
      json_hash(%({"action": "accept", "content": {"name": "John Doe", "age": 31, "verified": false}})))
  end

  it "keeps the values an answer gives" do
    question = form(%({"status": {"type": "string", "enum": ["active", "inactive"], "default": "active"}}))

    question.answer(status: "inactive")

    question.answered?.should be_true
    content(question).should eq(JSON.parse(%({"status": "inactive"})))
  end

  it "takes the one value of a question with one field" do
    question = form(%({"environment": {"type": "string", "enum": ["staging", "production"]}}))

    question.answer("production")

    content(question).should eq(JSON.parse(%({"environment": "production"})))
  end

  it "takes the values of a question with several fields by name, or as a Hash" do
    question = form(%({"name": {"type": "string"}, "age": {"type": "integer"}}))

    expect_raises(ArgumentError, /asks for name and age/) { question.answer("Ada") }

    question.answer({"name" => "Ada", "age" => 36})

    content(question).should eq(JSON.parse(%({"name": "Ada", "age": 36})))
  end

  it "turns the Strings a form sends into the types the fields ask for" do
    question = form(<<-JSON)
      {"seats": {"type": "integer"}, "budget": {"type": "number"}, "window": {"type": "boolean"},
       "meals": {"type": "array"}}
      JSON

    question.answer(seats: "2", budget: "149.5", window: "1", meals: ["", "vegetarian"])

    content(question).should eq(JSON.parse(%({"seats": 2, "budget": 149.5, "window": true, "meals": ["vegetarian"]})))

    question.answer(meals: "vegetarian")

    content(question).should eq(JSON.parse(%({"meals": ["vegetarian"]})))
  end

  it "leaves out a multi-select answered with nothing but blanks" do
    question = form(%({"meals": {"type": "array"}, "seats": {"type": "integer"}}))

    question.answer(meals: [""], seats: "1")

    content(question).should eq(JSON.parse(%({"seats": 1})))
  end

  describe "typed list items" do
    it "turns integer form values into the integers the list asks for" do
      question = form(%({"seats": {"type": "array", "items": {"type": "integer"}}}))

      question.answer(seats: [" 2 ", "", "3"])

      content(question).should eq(JSON.parse(%({"seats": [2, 3]})))
    end

    it "refuses an invalid integer item without recording the answer" do
      question = form(%({"seats": {"type": "array", "title": "Seats", "items": {"type": "integer"}}}))

      expect_raises(ArgumentError, "Seats takes a whole number.") { question.answer(seats: %w[2 bad]) }
      question.answered?.should be_false
    end

    it "refuses a number item that overflows" do
      question = form(%({"prices": {"type": "array", "title": "Prices", "items": {"type": "number"}}}))

      expect_raises(ArgumentError, "Prices takes a number.") { question.answer(prices: %w[1.5 1e400]) }
      question.answered?.should be_false
    end

    it "types the single text value a list takes as one item" do
      question = form(%({"seats": {"type": "array", "items": {"type": "integer"}}}))

      question.answer(seats: "2")

      content(question).should eq(JSON.parse(%({"seats": [2]})))
    end

    it "still refuses a value that is not a list" do
      question = form(%({"seats": {"type": "array", "items": {"type": "integer"}}}))

      expect_raises(ArgumentError, /takes a list/) { question.answer(seats: 2) }
    end

    it "keeps native integers as integers" do
      question = form(%({"seats": {"type": "array", "items": {"type": "integer"}}}))

      question.answer(seats: [0, -2, Int64::MAX])

      content(question).should eq(JSON.parse(%({"seats": [0, -2, #{Int64::MAX}]})))
    end

    it "types number items by the same rules as scalar fields" do
      question = form(%({"values": {"type": "array", "items": {"type": "number"}}}))

      question.answer(values: ["2.5", 0])

      content(question).should eq(JSON.parse(%({"values": [2.5, 0]})))
    end

    it "types boolean items by the same rules as scalar fields" do
      question = form(%({"values": {"type": "array", "items": {"type": "boolean"}}}))

      question.answer(values: ["yes", false])

      content(question).should eq(JSON.parse(%({"values": [true, false]})))
    end

    it "types string items by the same rules as scalar fields" do
      question = form(%({"values": {"type": "array", "items": {"type": "string"}}}))

      question.answer(values: [:red, " blue "])

      content(question).should eq(JSON.parse(%({"values": ["red", "blue"]})))
    end

    it "refuses a non-string item in a string list" do
      question = form(%({"tags": {"type": "array", "items": {"type": "string"}}}))

      expect_raises(ArgumentError, /takes text/) { question.answer(tags: [1]) }
    end

    it "checks offered choices after typing each item" do
      question = form(%({"seats": {"type": "array", "items": {"type": "integer", "enum": [1, 2]}}}))

      question.answer(seats: ["2"])

      content(question).should eq(JSON.parse(%({"seats": [2]})))
      expect_raises(ArgumentError, /not one of the choices/) { question.answer(seats: ["3"]) }
    end

    it "leaves untyped lists unchanged" do
      question = form(%({"values": {"type": "array"}}))

      question.answer(values: ["2", false])

      content(question).should eq(JSON.parse(%({"values": ["2", false]})))
    end

    it "leaves item schemas with no primitive type unchanged" do
      question = form(%({"values": {"type": "array", "items": {"type": "object"}}}))

      question.answer(values: [{"value" => 2}])

      content(question).should eq(JSON.parse(%({"values": [{"value": 2}]})))
    end

    it "keeps nested lists without imposing a primitive item type" do
      question = form(%({"values": {"type": "array", "items": {"type": "array"}}}))

      question.answer(values: [[" x "]])

      content(question).should eq(JSON.parse(%({"values": [["x"]]})))
    end

    it "keeps the default for an optional list whose items are all blank" do
      question = form(%({"seats": {"type": "array", "items": {"type": "integer"}, "default": [1]}}))

      question.answer(seats: [" ", nil])

      content(question).should eq(JSON.parse(%({"seats": [1]})))
    end

    it "still requires a list with no nonblank items to be answered" do
      question = form(%({"seats": {"type": "array", "items": {"type": "integer"}}}), ["seats"])

      expect_raises(ArgumentError, /needs an answer/) { question.answer(seats: [" "]) }
    end
  end

  it "keeps its id when saved and loaded, and takes the key of one saved without an id" do
    question = form(%({"name": {"type": "string"}}))

    CrystalLLM::Question.from_h(question.to_h).id.should eq(question.id)
    CrystalLLM::Question.from_h(question.to_h.reject("id")).id.should eq("profile")
    question.id.should_not eq("profile")
    question.id.should match(/\A[0-9a-f]{16}\z/)
  end

  it "refuses a value that is not of the type a field asks for" do
    question = form(<<-JSON)
      {"seats": {"type": "integer", "title": "Seats"}, "name": {"type": "string"},
       "window": {"type": "boolean"}, "meals": {"type": "array"}}
      JSON

    expect_raises(ArgumentError, /Seats takes a whole number/) { question.answer(seats: "two") }
    expect_raises(ArgumentError, /Seats takes a whole number/) { question.answer(seats: {value: 2}) }
    expect_raises(ArgumentError, /Seats takes a whole number/) { question.answer(seats: 2.5) }
    expect_raises(ArgumentError, /Name takes text/) { question.answer(name: 36) }
    expect_raises(ArgumentError, /Window takes true or false/) { question.answer(window: "maybe") }
    expect_raises(ArgumentError, /Meals takes a list/) { question.answer(meals: {"a" => 1}) }
    question.answered?.should be_false
  end

  it "takes values of the type a field asks for, and a Symbol as text" do
    question = form(<<-JSON)
      {"seats": {"type": "number"}, "name": {"type": "string", "enum": ["ada", "grace"]},
       "window": {"type": "boolean"}, "notes": {}}
      JSON

    question.answer(seats: 2, name: :ada, window: false, notes: {"any" => "thing"})

    content(question).should eq(
      JSON.parse(%({"seats": 2, "name": "ada", "window": false, "notes": {"any": "thing"}})))
  end

  ["1e309", "-1e309", Float64::INFINITY, -Float64::INFINITY, Float64::NAN].each do |value|
    it "refuses a non-finite numeric answer of #{value.inspect}" do
      question = form(%({"budget": {"type": "number", "title": "Budget"}}))

      expect_raises(ArgumentError, "Budget takes a number.") { question.answer(budget: value) }
      question.answered?.should be_false
    end
  end

  [0, -1.5, 1e308, "-1.5", "1e308"].each do |value|
    it "keeps a finite numeric answer of #{value.inspect} serializable" do
      question = form(%({"budget": {"type": "number"}}))

      question.answer(budget: value)

      expected = value.is_a?(String) ? value.to_f : value
      content(question)["budget"].should eq(expected)
      question.to_h.to_json.should contain("budget")
    end
  end

  it "lists the choices of fields that give them titles" do
    question = form(<<-JSON)
      {"size": {"type": "string", "oneOf": [{"const": "s", "title": "Small"}, {"const": "l", "title": "Large"}]},
       "tags": {"type": "array", "items": {"anyOf": [{"const": "a", "title": "A"}]}}}
      JSON

    question.fields.map(&.choices).should eq([%w[s l], %w[a]])
  end

  it "gives each choice the title its field gives it" do
    question = form(<<-JSON)
      {"size": {"type": "string", "oneOf": [{"const": "s", "title": "Small"}, {"const": "l", "title": "Large"}]},
       "tags": {"type": "array", "items": {"anyOf": [{"const": "a", "title": "A"}]}}}
      JSON

    question.fields.map(&.choice_titles).should eq([{"s" => "Small", "l" => "Large"}, {"a" => "A"}])
  end

  it "reads the titles of choices from the names listed beside them" do
    question = form(%({"size": {"type": "string", "enum": ["s", "l"], "enumNames": ["Small", "Large"]}}))

    question.fields.first.choices.should eq(%w[s l])
    question.fields.first.choice_titles.should eq({"s" => "Small", "l" => "Large"})
  end

  it "reads the names of the choices of a list from the list items" do
    question = form(<<-JSON)
      {"tags": {"type": "array", "items": {"type": "string", "enum": ["a", "b"], "enumNames": ["Alpha", "Beta"]}}}
      JSON

    question.fields.first.choices.should eq(%w[a b])
    question.fields.first.choice_titles.should eq({"a" => "Alpha", "b" => "Beta"})
  end

  it "titles a choice with its value when the field gives it no title" do
    question = form(<<-JSON)
      {"seat": {"type": "string", "enum": ["window", "aisle"]},
       "size": {"type": "string", "enum": ["s", "l"], "enumNames": ["Small"]},
       "card": {"type": "string", "oneOf": [{"const": "17", "title": "bank"}, {"const": "42"}]},
       "tags": {"type": "array", "items": {"type": "string", "enum": ["a", "b"]}}}
      JSON

    question.fields.map(&.choice_titles).should eq([
      {"window" => "window", "aisle" => "aisle"}, {"s" => "Small", "l" => "l"},
      {"17" => "bank", "42" => "42"}, {"a" => "a", "b" => "b"},
    ])
  end

  it "keeps choices apart that share a title" do
    question = form(<<-JSON)
      {"card": {"type": "string", "oneOf": [{"const": "17", "title": "bank"}, {"const": "42", "title": "bank"}]}}
      JSON

    question.fields.first.choice_titles.should eq({"17" => "bank", "42" => "bank"})
  end

  it "gives no choice titles for a field without choices" do
    question = form(%({"name": {"type": "string"}}))

    question.fields.first.choices.should be_nil
    question.fields.first.choice_titles.should be_nil
  end

  it "describes the fields it asks for" do
    question = form(<<-JSON, ["name"])
      {"name": {"type": "string", "title": "Name", "description": "As on the passport"},
       "age": {"type": "integer", "default": 30}}
      JSON

    name, age = question.fields
    name.name.should eq("name")
    name.type.should eq("string")
    name.title.should eq("Name")
    name.description.should eq("As on the passport")
    name.required?.should be_true
    name.default.should be_nil
    age.required?.should be_false
    age.default.should eq(30)
    question.message.should eq("Your profile")
    question.key.should eq("profile")
    question.tool_call.should be_nil
    question.form?.should be_true
  end

  it "refuses a field the question does not ask for" do
    question = form(%({"name": {"type": "string"}}))

    expect_raises(ArgumentError, /does not ask for age/) { question.answer(name: "Ada", age: 36) }
  end

  it "refuses a choice the field does not offer, one by one in a multi-select" do
    question = form(%({"colors": {"type": "array", "items": {"type": "string", "enum": ["red", "green"]}}}))

    expect_raises(ArgumentError, /"blue" is not one of the choices/) { question.answer(colors: %w[red blue]) }
  end

  it "needs the required fields, and counts a blank one as left out" do
    question = form(%({"name": {"type": "string", "title": "Name"}}), ["name"])

    expect_raises(ArgumentError, /Name needs an answer/) { question.answer(name: " ") }
    question.answered?.should be_false
  end

  it "lists the choices of a multi-select field without titles" do
    question = form(%({"colors": {"type": "array", "items": {"type": "string", "enum": ["red", "green", "blue"]}}}))

    question.fields.first.choices.should eq(%w[red green blue])
  end

  it "accepts a page to visit without content, and refuses a value for it" do
    question = CrystalLLM::Question.new("connect", json_hash(%({"mode": "url", "url": "https://example.com/connect"})))

    expect_raises(ArgumentError, /takes no answer/) { question.answer("done") }

    question.answer("  ")

    question.response.should eq(json_hash(%({"action": "accept"})))
    question.form?.should be_false
    question.url?.should be_true
  end

  it "declines" do
    question = form(%({"name": {"type": "string"}}))

    question.decline

    question.response.should eq(json_hash(%({"action": "decline"})))
  end

  it "leaves approving to approvals" do
    question = form(%({"name": {"type": "string"}}))

    expect_raises(ArgumentError, /answer it instead/) { question.approve }
  end

  it "keeps the note it was declined with, and takes a blank note as none" do
    form(%({"name": {"type": "string"}})).decline("Not now").response
      .should eq(json_hash(%({"action": "decline", "note": "Not now"})))
    form(%({"name": {"type": "string"}})).decline(" \n").response.should eq(json_hash(%({"action": "decline"})))
  end

  it "keeps a Hash it was declined with, and takes an empty Hash as none" do
    form(%({"name": {"type": "string"}})).decline({error: "Denied"}).response
      .should eq(json_hash(%({"action": "decline", "note": {"error": "Denied"}})))
    form(%({"name": {"type": "string"}})).decline({} of String => String).response
      .should eq(json_hash(%({"action": "decline"})))
  end

  it "reads in one line" do
    question = form(%({"name": {"type": "string"}}))

    question.inspect.should match(/\A#<CrystalLLM::Question id: "[0-9a-f]+", message: "Your profile", fields: \["name"\]>\z/)
  end

  describe ".asked" do
    it "asks for free text, one of some choices, or a page to visit" do
      text = CrystalLLM::Question.asked(0, "Name?")
      choice = CrystalLLM::Question.asked(1, "Seat?", choices: [:window, 17])
      page = CrystalLLM::Question.asked(2, "Connect", url: "https://example.com/connect")

      text.key.should eq("ask_0")
      text.fields.map(&.name).should eq(["answer"])
      text.fields.first.required?.should be_true
      choice.fields.first.choices.should eq(%w[window 17])
      page.url.should eq("https://example.com/connect")
      page.fields.should be_empty
    end

    it "takes two questions that ask the same as one, whatever address a page has" do
      first = CrystalLLM::Question.asked(0, "Connect", url: "https://example.com/connect?state=1")
      second = CrystalLLM::Question.asked(0, "Connect", url: "https://example.com/connect?state=2")
      other = CrystalLLM::Question.asked(0, "Reconnect", url: "https://example.com/connect?state=1")

      first.asks?(second).should be_true
      first.asks?(other).should be_false
      CrystalLLM::Question.asked(0, "Seat?", choices: %w[a b])
        .asks?(CrystalLLM::Question.asked(0, "Seat?", choices: %w[a c])).should be_false
    end
  end

  describe "an approval" do
    tool_call = CrystalLLM::ToolCall.new(id: "call_1", name: "issue_refund")

    it "asks whether its call may run, under the call's id" do
      question = CrystalLLM::Question.approval(tool_call, chat: nil)

      question.approval?.should be_true
      question.form?.should be_false
      question.id.should eq("call_1")
      question.message.should be_nil
      question.tool_call.should be(tool_call)
      question.inspect.should eq(%(#<CrystalLLM::Question id: "call_1", approval: true, tool_call: "issue_refund">))
    end

    it "is approved, or answered without a value" do
      CrystalLLM::Question.approval(tool_call, chat: nil).approve.response.should eq(CrystalLLM::Question::ACCEPTED)
      CrystalLLM::Question.approval(tool_call, chat: nil).answer.response.should eq(CrystalLLM::Question::ACCEPTED)
    end

    it "names the call a decision approves" do
      approval = CrystalLLM::Question.approval(tool_call, chat: nil)

      CrystalLLM::Question.decided_call(approval, "answer").should be(tool_call)
      CrystalLLM::Question.decided_call(tool_call, "answer").should be(tool_call)
      CrystalLLM::Question.decided_call("call_1", "answer").should eq("call_1")
      expect_raises(ArgumentError, "This question is not an approval: decline it instead.") do
        CrystalLLM::Question.decided_call(form(%({"name": {"type": "string"}})), "decline")
      end
    end
  end

  describe "a question from a chat" do
    tool_call = CrystalLLM::ToolCall.new(id: "call_1", name: "book_flight")

    it "has its tool call's id before its own" do
      question = CrystalLLM::Question.from_h(json_hash(%({"id": "abc", "key": "ask_0", "params": {}})),
        tool_call: tool_call)

      question.id.should eq("call_1/abc")
    end

    it "hands its answer, its refusal, and its approval to the chat" do
      chat = RecordingChat.new
      question = CrystalLLM::Question.from_h(
        json_hash(%({"id": "abc", "key": "ask_0", "params": {"message": "Seat?"}})), tool_call: tool_call, chat: chat)
      approval = CrystalLLM::Question.approval(tool_call, chat: chat)

      question.answer("window", row: 3).should be(question)
      question.decline("Later")
      approval.approve(remember: true)

      chat.calls.should eq([
        %(answer call_1/abc "window" {"row":3}),
        %(decline call_1/abc "Later"),
        "approve call_1 true",
      ])
      question.answered?.should be_false
    end
  end

  describe "#answered_input" do
    it "records a response on the question that still waits for one" do
      tool_call = CrystalLLM::ToolCall.new(id: "call_1", name: "book_flight")
      first = CrystalLLM::Question.asked(0, "Name?").respond(CrystalLLM::Question::ACCEPTED)
      second = CrystalLLM::Question.asked(1, "Seat?")
      input = {"requests" => JSON::Any.new([JSON::Any.new(first.to_h), JSON::Any.new(second.to_h)])}
      waiting = CrystalLLM::Question.from_h(second.to_h, tool_call: tool_call)

      answered = waiting.answered_input(input, CrystalLLM::Question::DECLINED)

      answered["requests"].as_a.map(&.["response"]["action"]).should eq(%w[accept decline])
      input["requests"].as_a.last.as_h.has_key?("response").should be_false
    end
  end

  describe "#asked_answer" do
    it "returns what Tool#ask returns for the answer" do
      text = CrystalLLM::Question.asked(0, "Name?").answer("Ada")
      page = CrystalLLM::Question.asked(0, "Connect", url: "https://example.com").answer
      declined = CrystalLLM::Question.asked(0, "Name?").decline

      text.asked_answer(false).should eq("Ada")
      text.asked_answer(true).should eq(json_hash(%({"answer": "Ada"})))
      page.asked_answer(false).should be_true
      declined.asked_answer(false).should be_nil
      CrystalLLM::Question.asked(0, "Name?").asked_answer(false).should be_nil
    end
  end
end
