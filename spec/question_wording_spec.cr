# ported from spec/ruby_llm/question_wording_spec.rb @ ruby_llm 2.2.3

require "./spec_helper"

private def form(properties : String, required = [] of String) : CrystalLLM::Question
  schema = {"properties" => JSON.parse(properties), "required" => CrystalLLM::Support::JSONValue.from(required)}
  CrystalLLM::Question.new("profile",
    {"message" => JSON::Any.new("Your profile"), "requestedSchema" => JSON::Any.new(schema)})
end

private def refusal(question : CrystalLLM::Question, value = nil, **values) : String?
  question.answer(value, **values)
  nil
rescue error : ArgumentError
  error.message
end

# What an app shows a person under a form when their answer can't be taken.
describe CrystalLLM::Question do
  it "names an untitled field as a person reads it, in a whole sentence" do
    question = form(%({"release_name": {"type": "string"}, "notes": {"type": "string"}}), ["release_name"])

    expect_raises(ArgumentError, "Release name needs an answer.") { question.answer(notes: "x") }
  end

  it "ends a titled field's refusal with a full stop" do
    question = form(%({"environment": {"type": "string", "title": "Environment"}}), ["environment"])

    expect_raises(ArgumentError, "Environment needs an answer.") { question.answer({} of String => String) }
  end

  it "takes a text answer without the spaces around it" do
    question = form(%({"environment": {"type": "string"}}))

    question.answer("  staging ")

    question.response.not_nil!["content"].should eq(JSON.parse(%({"environment": "staging"})))
  end

  it "names a field in words, keeping the capitals of an abbreviation" do
    names = %w[releaseName release-name customerID URLPath api_key]
    questions = names.map do |name|
      form(%({"#{name}": {"type": "string"}, "notes": {"type": "string"}}), [name])
    end

    questions.map { |question| refusal(question, notes: "x") }.should eq([
      "Release name needs an answer.", "Release name needs an answer.", "Customer ID needs an answer.",
      "URL path needs an answer.", "Api key needs an answer.",
    ])
  end

  it "calls the one field of a question without a title the question" do
    question = form(%({"answer": {"type": "integer"}}), ["answer"])

    refusal(question, " ").should eq("The question needs an answer.")
    refusal(question, "many").should eq("The question takes a whole number.")
  end

  it "counts text of spaces alone as left out" do
    question = form(%({"environment": {"type": "string", "title": "Environment"}, "notes": {"type": "string"}}),
      ["environment"])

    expect_raises(ArgumentError, "Environment needs an answer.") do
      question.answer(environment: " \t\n ", notes: "   ")
    end
  end

  it "takes the text of a list without the spaces around each item, leaving out blank ones" do
    question = form(%({"tags": {"type": "array", "items": {"type": "string", "enum": ["red", "green"]}}}))

    question.answer(tags: [" red ", "  ", "green\n"])

    question.response.not_nil!["content"].should eq(JSON.parse(%({"tags": ["red", "green"]})))
  end

  it "takes a choice and a switch typed with spaces around them" do
    question = form(<<-JSON)
      {"seat": {"type": "string", "enum": ["window", "aisle"]}, "window": {"type": "boolean"},
       "seats": {"type": "integer"}}
      JSON

    question.answer(seat: " aisle ", window: " Yes ", seats: " 2 ")

    question.response.not_nil!["content"].should eq(JSON.parse(%({"seat": "aisle", "window": true, "seats": 2})))
  end

  it "names the choices in words when an answer is not one of them" do
    two = form(%({"seat": {"type": "string", "enum": ["window", "aisle"]}}))
    four = form(%({"seat": {"type": "string", "enum": ["window", "aisle", "exit row", "bulkhead"]}}))

    expect_raises(ArgumentError, %("middle" is not one of the choices: window or aisle.)) { two.answer("middle") }
    expect_raises(ArgumentError, %("middle" is not one of the choices: window, aisle, exit row, or bulkhead.)) do
      four.answer(" middle ")
    end
  end

  it "says a value of the wrong type in a whole sentence" do
    question = form(<<-JSON)
      {"seats": {"type": "integer"}, "first_name": {"type": "string"}, "window": {"type": "boolean"},
       "meals": {"type": "array"}, "price": {"type": "number"}}
      JSON

    [refusal(question, seats: "two"), refusal(question, first_name: 36), refusal(question, window: "maybe"),
     refusal(question, meals: {"a" => 1}), refusal(question, price: "free")].should eq([
      "Seats takes a whole number.", "First name takes text.", "Window takes true or false.",
      "Meals takes a list.", "Price takes a number.",
    ])
  end

  it "names the fields it asks for, and those it does not, in whole sentences" do
    question = form(%({"name": {"type": "string"}, "age": {"type": "integer"}, "city": {"type": "string"}}))

    refusal(question, "Ada").should eq("The question asks for name, age, and city: give each by name.")
    refusal(question, name: "Ada", role: "x").should eq("The question does not ask for role.")
    refusal(question, role: "x", team: "y").should eq("The question does not ask for role or team.")
  end

  it "says in a whole sentence that an approval or a page to visit takes no answer" do
    page = CrystalLLM::Question.new("connect", json_hash(%({"mode": "url", "url": "https://example.com/connect"})))
    approval = CrystalLLM::Question.new("approval", {} of String => JSON::Any, approval: true)

    refusal(page, "done").should eq("A page to visit takes no answer.")
    refusal(approval, "yes").should eq("An approval takes no answer.")
  end

  it "says in a whole sentence that a question is not an approval" do
    question = form(%({"name": {"type": "string"}}))

    expect_raises(ArgumentError, "This question is not an approval: answer it instead.") { question.approve }
  end
end
