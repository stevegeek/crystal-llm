# ported from spec/ruby_llm/protocol/request_shapes/analysis_spec.rb @ ruby_llm 2.2.3.

require "../../spec_helper"

private alias Analysis = CrystalLLM::Protocol::RequestShapes::Analysis
private alias PartSpec = CrystalLLM::Protocol::RequestShapes::PartSpec
private alias TurnSpec = CrystalLLM::Protocol::RequestShapes::TurnSpec

private def part(kind, **attributes) : PartSpec
  PartSpec.new(**attributes, kind: kind)
end

private def text : PartSpec
  part(:text, measure: 5)
end

private def call(name, id : String? = nil, signed : Bool = false) : PartSpec
  part(:tool_call, name: name, call_id: id, measure: 2, signed: signed)
end

private def result(name : String? = nil, id : String? = nil) : PartSpec
  part(:tool_result, name: name, result_id: id, measure: 9)
end

private def turn(index : Int32, speaker, *parts : PartSpec) : TurnSpec
  TurnSpec.new(index: index, role: speaker.to_s, speaker: speaker, parts: parts.to_a.map(&.as(PartSpec)))
end

private def turn(index : Int32, speaker) : TurnSpec
  TurnSpec.new(index: index, role: speaker.to_s, speaker: speaker, parts: [] of PartSpec)
end

private def analysis(turns, pairing = "id", rules = [] of String) : Analysis
  Analysis.new(turns, pairing: pairing, rules: rules)
end

# Each problem as its Hash without the message, as JSON.
private def problems(turns, pairing = "id", rules = [] of String) : Array(String)
  analysis(turns, pairing, rules).problems.map(&.to_h.reject("message").to_json)
end

describe CrystalLLM::Protocol::RequestShapes::Analysis do
  it "pairs results with calls by id, names them after their calls, and shows the id of a result with no call" do
    turns = [turn(0, :user, text), turn(1, :model, call("lookup", id: "a"), call("fetch", id: "b")),
             turn(2, :tool, result(id: "b"), result(id: "a")), turn(3, :model, call("lookup", id: "c")),
             turn(4, :tool, result(id: "z"))]
    subject = analysis(turns)

    subject.tool_rounds.map(&.to_h.to_json).should eq([
      %({"turn":1,"calls":2,"results":2,"paired":true}),
      %({"turn":3,"calls":1,"results":1,"paired":false}),
    ])
    turns[2].parts.map(&.name).should eq(%w[fetch lookup])
    subject.problems.map(&.to_s).should eq([
      "problem at #3: 1 call and 1 result that do not pair up",
      "problem at #4, part 0: result answers no call in the request (call id z)",
    ])
  end

  it "pairs results with calls by position and name where the provider sends no ids" do
    turns = [turn(0, :user, text), turn(1, :model, call("lookup"), call("fetch")),
             turn(2, :tool, result(name: "fetch"), result(name: "lookup")), turn(3, :model, call("lookup"))]

    analysis(turns, "position").problems.map(&.to_s).should eq([
      "problem at #1: 2 calls and 2 results that do not pair up", "problem at #3: 1 call but 0 results",
    ])
  end

  it "counts the model calls of the current turn" do
    turns = [turn(0, :user, text), turn(1, :model, call("a", id: "1")), turn(2, :tool, result(id: "1")),
             turn(3, :model, call("a", id: "2")), turn(4, :tool, result(id: "2"))]

    analysis(turns).step.should eq(3)
    analysis([turn(0, :model, text)]).step.should be_nil
  end

  it "wants the first call of each step in the current turn signed, when the protocol requires it" do
    turns = [turn(0, :user, text), turn(1, :model, call("a")), turn(2, :tool, result(name: "a")),
             turn(3, :user, text), turn(4, :model, call("a", signed: true), call("b")),
             turn(5, :tool, result(name: "a"), result(name: "b")), turn(6, :model, text, call("c"))]

    problems(turns, "position", %w[signed_steps]).should eq([
      %({"kind":"unpaired_round","turn":6}), %({"kind":"unsigned_call","turn":6,"part":1}),
    ])
  end

  it "finds parts with no data, empty turns, unsigned thinking, and roles out of order" do
    turns = [turn(0, :system, text), turn(1, :model, part(:thinking, measure: 4)), turn(2, :user),
             turn(3, :user, part(:thinking, signed: true, without_data: true))]

    problems(turns, "id", %w[signed_thinking alternating_roles]).should eq([
      %({"kind":"role_order","turn":1}), %({"kind":"unsigned_thinking","turn":1,"part":0}),
      %({"kind":"empty_turn","turn":2}), %({"kind":"role_order","turn":3}),
      %({"kind":"part_without_data","turn":3,"part":0}),
    ])
  end

  it "keeps the first 10 and last 50 turns of a long conversation, and finds problems in all of them" do
    turns = (0..69).map { |index| turn(index, index.odd? ? :model : :user, text) }
    turns[31] = turn(31, :model, call("lookup", id: "x"))
    subject = analysis(turns)

    subject.kept_turns.map(&.index).should eq((0..9).to_a + (20..69).to_a)
    subject.tool_rounds.map(&.turn).should eq([31])
    subject.problems.map(&.turn).should eq([31])
  end

  it "keeps every turn of a short conversation" do
    turns = (0..59).map { |index| turn(index, index.odd? ? :model : :user, text) }

    analysis(turns).kept_turns.size.should eq(60)
  end

  it "describes a part of another kind with no data as a part" do
    turns = [turn(0, :user, part(:other, without_data: true))]

    analysis(turns).problems.map(&.to_s).should eq(["problem at #0, part 0: part carries no data"])
  end

  describe CrystalLLM::Protocol::RequestShapes::PartSpec do
    it "builds the Part a shape shows, without its ids" do
      spec = part(:tool_call, name: "lookup", measure: 4, call_id: "secret-id", signed: true)

      spec.call?.should be_true
      spec.result?.should be_false
      spec.to_part.to_h.to_json.should eq(%({"kind":"tool_call","name":"lookup","chars":4,"signed":true}))
    end
  end

  describe CrystalLLM::Protocol::RequestShapes::TurnSpec do
    it "builds the Turn a shape shows" do
      spec = turn(2, :model, text)

      spec.model?.should be_true
      spec.to_turn.to_s.should eq("#2 model: text (5 chars)")
    end
  end
end
