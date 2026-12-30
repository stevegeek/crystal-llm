# ported from spec/ruby_llm/request_shape_spec.rb @ ruby_llm 2.3.0.

require "./spec_helper"

private def part(**options) : CrystalLLM::RequestShape::Part
  CrystalLLM::RequestShape::Part.new(**options)
end

private def turn(index : Int32, role : String?, parts : Array(CrystalLLM::RequestShape::Part)) : CrystalLLM::RequestShape::Turn
  CrystalLLM::RequestShape::Turn.new(index: index, role: role, parts: parts)
end

private def shape : CrystalLLM::RequestShape
  CrystalLLM::RequestShape.new(
    provider: "gemini", model: "gemini-2.5-flash", step: 3,
    payload_keys: %w[contents generationConfig tools], thinking_settings: json_hash(%({"thinkingBudget": -1})),
    instructions: [part(kind: :text, size: 240)],
    turns: [
      turn(0, "user", [part(kind: :text, size: 17)]),
      turn(1, "model", [part(kind: :thinking, signed: true), part(kind: :tool_call, name: "find_tasks", size: 42)]),
      turn(2, "user", [part(kind: :tool_result, name: "find_tasks", size: 6859)]),
      turn(70, "user", [part(kind: :image, size: 1, unit: :bytes, source: :inline, mime_type: "image/png")]),
    ],
    turn_count: 71, omitted_turns: 67, tool_names: %w[find_tasks],
    tool_rounds: [CrystalLLM::RequestShape::ToolRound.new(turn: 1, calls: 1, results: 1, paired: true)],
    problems: [CrystalLLM::RequestShape::Problem.new(kind: :part_without_data, turn: 1, part: 0,
      message: "thinking part carries no data")]
  )
end

describe CrystalLLM::RequestShape do
  describe "#to_s" do
    it "spells out the request, one turn per line, with units" do
      shape.to_s.should eq(<<-SHAPE)
        gemini, gemini-2.5-flash, model call 3 of the turn, after 2 tool rounds
        payload keys: contents, generationConfig, tools
        thinking: thinkingBudget -1
        instructions: text (240 chars)
        #0 user: text (17 chars)
        #1 model: thinking (no text), signed, call find_tasks (args 42 chars)
        #2 user: result find_tasks (6859 chars)
        (67 turns omitted)
        #70 user: image/png (1 byte)
        tools: find_tasks
        tool round at #1: 1 call, 1 result, paired
        problem at #1, part 0: thinking part carries no data
        SHAPE
    end

    it "says when it finds no problems, and leaves out what the request does not send" do
      shape = CrystalLLM::RequestShape.new(turns: [turn(0, nil, [] of CrystalLLM::RequestShape::Part)], step: 1)

      shape.to_s.should eq("model call 1 of the turn\n#0: no parts\nno problems found")
    end

    it "counts one tool round and one omitted turn in the singular" do
      shape = CrystalLLM::RequestShape.new(
        turns: [turn(0, "user", [part(kind: :text, size: 1)]), turn(2, "user", [part(kind: :text, size: 2)])],
        step: 2, thinking_settings: json_hash(%({"effort": "high", "includeThoughts": true}))
      )

      shape.to_s.should eq(<<-SHAPE)
        model call 2 of the turn, after 1 tool round
        thinking: effort high, includeThoughts true
        #0 user: text (1 char)
        (1 turn omitted)
        #2 user: text (2 chars)
        no problems found
        SHAPE
    end
  end

  describe "#to_h" do
    it "keeps the same keys whatever the request sends" do
      keys = %w[provider model step payload_keys thinking_settings instructions turn_count omitted_turns turns
        tool_names tool_rounds problems]

      shape.to_h.keys.should eq(keys)
      CrystalLLM::RequestShape.new(turns: [] of CrystalLLM::RequestShape::Turn).to_h.should eq(json_hash(<<-JSON))
        {"provider": null, "model": null, "step": null, "payload_keys": [], "thinking_settings": {},
         "instructions": [], "turn_count": 0, "omitted_turns": 0, "turns": [], "tool_names": [],
         "tool_rounds": [], "problems": []}
        JSON
    end

    it "describes every turn, round, and problem, with sizes under their units" do
      hash = shape.to_h

      hash["provider"].should eq(JSON::Any.new("gemini"))
      hash["model"].should eq(JSON::Any.new("gemini-2.5-flash"))
      hash["step"].should eq(JSON::Any.new(3_i64))
      hash["turn_count"].should eq(JSON::Any.new(71_i64))
      hash["omitted_turns"].should eq(JSON::Any.new(67_i64))
      hash["instructions"].should eq(JSON.parse(%([{"kind": "text", "chars": 240}])))
      hash["tool_rounds"].should eq(JSON.parse(%([{"turn": 1, "calls": 1, "results": 1, "paired": true}])))
      hash["problems"].should eq(JSON.parse(
        %([{"kind": "part_without_data", "turn": 1, "part": 0, "message": "thinking part carries no data"}])
      ))
      hash["turns"][1].should eq(JSON.parse(<<-JSON))
        {"index": 1, "role": "model",
         "parts": [{"kind": "thinking", "signed": true}, {"kind": "tool_call", "name": "find_tasks", "chars": 42}]}
        JSON
      hash["turns"][3]["parts"].should eq(JSON.parse(
        %([{"kind": "image", "bytes": 1, "source": "inline", "mime_type": "image/png"}])
      ))
    end
  end

  describe "#inspect" do
    it "summarizes the shape on one line" do
      shape.inspect.should eq(
        %(#<CrystalLLM::RequestShape provider: "gemini", model: "gemini-2.5-flash", turns: 71, problems: 1>)
      )
      shape.turns.first.inspect.should eq(
        %(#<CrystalLLM::RequestShape::Turn index: 0, role: "user", parts: "text (17 chars)">)
      )
    end
  end

  it "exposes what it was built with" do
    built = shape

    built.provider.should eq("gemini")
    built.model.should eq("gemini-2.5-flash")
    built.step.should eq(3)
    built.payload_keys.should eq(%w[contents generationConfig tools])
    built.thinking_settings.should eq(json_hash(%({"thinkingBudget": -1})))
    built.instructions.map(&.to_s).should eq(["text (240 chars)"])
    built.turn_count.should eq(71)
    built.omitted_turns.should eq(67)
    built.tool_names.should eq(%w[find_tasks])
    built.tool_rounds.size.should eq(1)
    built.problems.size.should eq(1)
  end

  describe CrystalLLM::RequestShape::Part do
    it "names media by its MIME type, or by its kind and where it comes from" do
      part(kind: :document, size: 120, unit: :bytes, source: :inline, mime_type: "application/pdf").to_s
        .should eq("application/pdf (120 bytes)")
      part(kind: :image, source: :url).to_s.should eq("image (url)")
      part(kind: :document, source: :file, mime_type: "application/pdf").to_s.should eq("application/pdf (file)")
      part(kind: :audio, source: :inline).to_s.should eq("audio (no data)")
    end

    it "names calls, results, and pieces it does not classify" do
      call = part(kind: :tool_call, name: "lookup", size: 1, signed: true)

      call.to_s.should eq("call lookup (args 1 char), signed")
      part(kind: :tool_result, size: 7).to_s.should eq("result (7 chars)")
      part(kind: :other, name: "cachePoint").to_s.should eq("cachePoint")
      part(kind: :other).to_s.should eq("part of no known kind")
      part(kind: :text, size: 3, unit: "token").to_s.should eq("text (3 tokens)")
    end

    it "reports whether it is signed" do
      part(kind: :text, size: 3, signed: true).signed?.should be_true
      part(kind: :text, size: 3).signed?.should be_false
      part(kind: :text, size: 3).to_h.should eq(json_hash(%({"kind": "text", "chars": 3})))
    end

    it "exposes its attributes and inspects as them" do
      media = part(kind: :image, size: 10, unit: :bytes, source: :inline, mime_type: "image/png")

      media.kind.should eq("image")
      media.size.should eq(10)
      media.unit.should eq("bytes")
      media.name.should be_nil
      media.source.should eq("inline")
      media.mime_type.should eq("image/png")
      part(kind: :text).unit.should be_nil
      media.inspect.should eq(
        %(#<CrystalLLM::RequestShape::Part kind: "image", bytes: 10, source: "inline", mime_type: "image/png">)
      )
    end
  end

  describe CrystalLLM::RequestShape::ToolRound do
    it "counts calls and results, and says whether they pair up" do
      round = CrystalLLM::RequestShape::ToolRound.new(turn: 4, calls: 2, results: 1, paired: false)

      round.to_s.should eq("tool round at #4: 2 calls, 1 result, not paired")
      round.paired?.should be_false
      round.turn.should eq(4)
      round.calls.should eq(2)
      round.results.should eq(1)
      round.inspect.should eq("#<CrystalLLM::RequestShape::ToolRound turn: 4, calls: 2, results: 1, paired: false>")
    end
  end

  describe CrystalLLM::RequestShape::Problem do
    it "names the one id a shape shows, and where the problem is" do
      problem = CrystalLLM::RequestShape::Problem.new(kind: :unmatched_result, turn: 6, part: 0, call_id: "toolu_01",
        message: "result answers no call in the request")

      problem.to_s.should eq("problem at #6, part 0: result answers no call in the request (call id toolu_01)")
      problem.kind.should eq("unmatched_result")
      problem.turn.should eq(6)
      problem.part.should eq(0)
      problem.call_id.should eq("toolu_01")
      problem.to_h["call_id"].should eq(JSON::Any.new("toolu_01"))
      CrystalLLM::RequestShape::Problem.new(kind: :empty_turn, turn: 2, message: "turn has no parts").to_s
        .should eq("problem at #2: turn has no parts")
      CrystalLLM::RequestShape::Problem.new(kind: :role_order, message: "roles out of order").to_s
        .should eq("problem: roles out of order")
    end

    it "inspects as its attributes" do
      problem = CrystalLLM::RequestShape::Problem.new(kind: :empty_turn, turn: 2, message: "turn has no parts")

      problem.inspect.should eq(
        %(#<CrystalLLM::RequestShape::Problem kind: "empty_turn", turn: 2, message: "turn has no parts">)
      )
    end
  end

  describe CrystalLLM::RequestShape::Turn do
    it "exposes its index, role, and parts" do
      entry = turn(3, "model", [part(kind: :thinking, size: 11), part(kind: :text, size: 13, signed: true)])

      entry.index.should eq(3)
      entry.role.should eq("model")
      entry.parts.size.should eq(2)
      entry.to_s.should eq("#3 model: thinking (11 chars), text (13 chars), signed")
    end
  end
end
