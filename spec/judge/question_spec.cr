# ported from spec/ruby_llm/judge/question_spec.rb @ ruby_llm 2.3.0
require "../spec_helper"

private def scope : CrystalLLM::Judge
  CrystalLLM::Judge.new
end

private def j(text : String) : JSON::Any
  JSON.parse(text)
end

describe CrystalLLM::Judge::Question do
  it "accepts omitted instructions and structured descriptions for either boolean outcome" do
    question = CrystalLLM::Judge::Question.new(:urgent, type: :probability,
      criteria: {true => {deadline: "today"}, false => nil})

    question.resolve(scope).criteria.should eq(j(%({"true": {"deadline": "today"}, "false": null})))
    question.resolve(scope).instructions.should eq(JSON::Any.new(nil))
    question.name.should eq("urgent")
    question.type.should eq("probability")
  end

  it "preserves arbitrary String option names and nil descriptions" do
    options = {"Billing & payments" => nil, "Other team" => ["Everything else"]}
    question = CrystalLLM::Judge::Question.new("Which team?", type: :choice, criteria: options)

    question.resolve(scope).criteria.should eq(j(%({"Billing & payments": null, "Other team": ["Everything else"]})))
  end

  it "rejects invalid question definitions" do
    expect_raises(ArgumentError, /instructions/) do
      CrystalLLM::Judge::Question.new(:question, type: :probability, instructions: 42).resolve(scope)
    end
    expect_raises(ArgumentError, /yes and no/) do
      CrystalLLM::Judge::Question.new(:question, type: :probability, criteria: {maybe: "Uncertain"}).resolve(scope)
    end
    expect_raises(ArgumentError, /duplicate outcomes/) do
      CrystalLLM::Judge::Question.new(:question, type: :probability,
        criteria: {:yes => "Yes", true => "Also yes"}).resolve(scope)
    end
    expect_raises(ArgumentError, /nonempty Hash/) do
      CrystalLLM::Judge::Question.new(:question, type: :choice, criteria: {} of String => String).resolve(scope)
    end
    expect_raises(ArgumentError, /nonempty String or Symbol names/) do
      CrystalLLM::Judge::Question.new(:question, type: :choice, criteria: {"" => "Blank"}).resolve(scope)
    end
    expect_raises(ArgumentError, /nonempty String or Symbol names/) do
      CrystalLLM::Judge::Question.new(:question, type: :choice, criteria: {true => "Boolean option name"}).resolve(scope)
    end
    expect_raises(ArgumentError, /Descriptions/) do
      CrystalLLM::Judge::Question.new(:question, type: :choice, criteria: {first: 42}).resolve(scope)
    end
    expect_raises(ArgumentError, /nonempty Array/) do
      CrystalLLM::Judge::Question.new(:question, type: :score, criteria: [] of String).resolve(scope)
    end
    expect_raises(ArgumentError, /nonempty Array/) do
      CrystalLLM::Judge::Question.new(:question, type: :score, criteria: {first: "First", second: "Second"}).resolve(scope)
    end
  end

  it "leaves the number of levels and their descriptions to the provider" do
    CrystalLLM::Judge::Question.new(:severity, type: :score, criteria: ["Only level"]).resolve(scope).criteria
      .should eq(j(%(["Only level"])))
    CrystalLLM::Judge::Question.new(:severity, type: :score, criteria: ["Calm", nil]).resolve(scope).criteria
      .should eq(j(%(["Calm", null])))
  end

  it "rejects conflicting value and block criteria" do
    expect_raises(ArgumentError, /criteria or a block/) do
      CrystalLLM::Judge::Question.new(:department, type: :choice, criteria: {billing: nil}) { {other: nil} }
    end
  end

  it "rejects unknown types and misspelled Hash fields" do
    expect_raises(ArgumentError, /Unknown judgment type/) { CrystalLLM::Judge::Question.from_h(:question, {type: nil}) }
    expect_raises(ArgumentError, /Unknown judgment type/) { CrystalLLM::Judge::Question.from_h(:question, {type: :text}) }
    expect_raises(ArgumentError, /Unknown judgment type/) { CrystalLLM::Judge::Question.from_h(:question, {type: 42}) }
    expect_raises(ArgumentError, /Unknown judgment type/) do
      CrystalLLM::Judge::Question.from_h(:question, {} of String => String)
    end
    expect_raises(ArgumentError, "Unknown question options: option") do
      CrystalLLM::Judge::Question.from_h(:question, {type: :choice, option: {billing: nil}})
    end
    expect_raises(ArgumentError, /Each question must be a Hash/) { CrystalLLM::Judge::Question.from_h(:question, "Urgent?") }
    expect_raises(ArgumentError, /Unknown judgment type/) do
      CrystalLLM::Judge::Question.new(:question, type: :text)
    end
    expect_raises(ArgumentError, /cannot be empty/) { CrystalLLM::Judge::Question.new("", type: :choice) }
  end

  it "builds a question from its definition, its criteria under the key its type names" do
    question = CrystalLLM::Judge::Question.from_h("team", {type: "choice", instructions: "Which team?",
                                                           options: {billing: "Payments"}})
    resolved = question.resolve(scope)

    {resolved.name, resolved.type}.should eq({"team", "choice"})
    resolved.instructions_data.should eq("Which team?")
    resolved.criteria_data.should eq(j(%({"billing": "Payments"})))
    CrystalLLM::Judge::Question.from_h("severity", j(%({"type": "score", "levels": ["Low"]}))).resolve(scope)
      .criteria_data.should eq(j(%(["Low"])))
    CrystalLLM::Judge::Question.new(:urgent, type: :probability).criteria_data.should be_nil
    question.inspect.should eq(%(#<CrystalLLM::Judge::Question name="team" type="choice">))
  end

  it "supports a proc returning a Hash through the same builder as a declaration block" do
    question = CrystalLLM::Judge::Question.new(:department, type: :choice, criteria: -> { {billing: ["Payments"]} })
    block_question = CrystalLLM::Judge::Question.new(:department, type: :choice) { {billing: ["Payments"]} }

    question.resolve(scope).criteria.should eq(j(%({"billing": ["Payments"]})))
    block_question.resolve(scope).criteria.should eq(j(%({"billing": ["Payments"]})))
    expect_raises(ArgumentError, /unresolved/) { question.criteria_data }
  end
end

describe CrystalLLM::Judge::Data do
  it "copies JSON-compatible values, rejecting what JSON cannot carry" do
    CrystalLLM::Judge::Data.copy({:a => [1, 2.5, "x", :y, true, nil]}).should eq(j(%({"a": [1, 2.5, "x", "y", true, null]})))
    CrystalLLM::Judge::Data.copy({a: {"b", 1}}).should eq(j(%({"a": ["b", 1]})))
    expect_raises(ArgumentError, /finite/) { CrystalLLM::Judge::Data.copy(j(%([1.0])).as_a.map { Float64::INFINITY }) }
    expect_raises(ArgumentError, /Unsupported judgment data: Time/) { CrystalLLM::Judge::Data.copy(Time.utc) }
    CrystalLLM::Judge::Data.description?(j(%(42))).should be_false
    CrystalLLM::Judge::Data.description?(j(%({"a": 1}))).should be_true
  end

  it "keeps a copy apart from the data it was made from" do
    data = {"levels" => ["Calm"]}
    copy = CrystalLLM::Judge::Data.copy(data)
    data["levels"] << "Angry"

    copy.should eq(j(%({"levels": ["Calm"]})))
  end

  it "resolves a Proc nested in a Hash once, when the judgment does" do
    calls = 0
    deferred = CrystalLLM::Judge::Data.copy({a: -> { calls += 1; "x" }, b: 1})

    deferred.should be_a(CrystalLLM::Judge::Data::Deferred)
    calls.should eq(0)
    CrystalLLM::Judge::Data.resolve(deferred, scope).should eq(j(%({"a": "x", "b": 1})))
    calls.should eq(1)
    expect_raises(ArgumentError, /unresolved/) { CrystalLLM::Judge::Data.resolved(deferred) }
  end
end
