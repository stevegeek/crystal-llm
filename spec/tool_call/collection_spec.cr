# ported from spec/ruby_llm/tool_call/collection_spec.rb @ ruby_llm 2.3.0.

require "../spec_helper"

private def second_call : CrystalLLM::ToolCall
  CrystalLLM::ToolCall.new(id: "call_b", name: "second")
end

private def first_call : CrystalLLM::ToolCall
  CrystalLLM::ToolCall.new(id: "call_a", name: "first")
end

describe CrystalLLM::ToolCall::Collection do
  it "enumerates tool calls in provider order" do
    second, first = second_call, first_call
    collection = CrystalLLM::ToolCall::Collection.new({"call_b" => second, "call_a" => first})

    collection.first.should be(second)
    collection.map(&.name).should eq(%w[second first])
    collection.to_a.should eq([second, first])
    collection.each.size.should eq(2)
  end

  it "yields a call, not a pair" do
    second, first = second_call, first_call
    collection = CrystalLLM::ToolCall::Collection.new({"call_b" => second, "call_a" => first})
    yielded = [] of CrystalLLM::ToolCall

    collection.each { |call| yielded << call }
    collection.each_value { |call| yielded << call }

    yielded.should eq([second, first, second, first])
  end

  it "reads a call by ID" do
    first = first_call
    collection = CrystalLLM::ToolCall::Collection.new({"call_b" => second_call, "call_a" => first})

    collection["call_a"].should be(first)
    collection["call_a"]?.should be(first)
    collection["missing"].should be_nil
    collection.fetch("call_a").should be(first)
    collection.fetch("missing", nil).should be_nil
    collection.fetch("missing") { |id| id }.should eq("missing")
    expect_raises(KeyError) { collection.fetch("missing") }
  end

  it "reads a streamed call by its ID when it is keyed by stream index" do
    first = first_call
    streamed = CrystalLLM::ToolCall::Collection.new({0 => first})

    streamed["call_a"].should be(first)
    streamed.fetch("call_a").should be(first)
    streamed.key?("call_a").should be_true
    streamed[0].should be(first)
    streamed["missing"].should be_nil
    streamed.keys.should eq([0_i64])
    streamed.except("call_a").should be_empty
  end

  it "reads a streamed call by its ID when its stream key is nil" do
    first = first_call
    streamed = CrystalLLM::ToolCall::Collection.new({nil => first})

    streamed["call_a"].should be(first)
    streamed.except("call_a").should be_empty
  end

  it "never matches a missing ID to a call without one" do
    fragment = CrystalLLM::ToolCall::Collection.new({0 => CrystalLLM::ToolCall.new(name: nil)})

    fragment[nil].should be_nil
    fragment.key?(nil).should be_false
    expect_raises(KeyError) { fragment.fetch(nil) }
    fragment.except(nil).size.should eq(1)
  end

  it "reports its size" do
    collection = CrystalLLM::ToolCall::Collection.new({"call_b" => second_call, "call_a" => first_call})

    collection.size.should eq(2)
    collection.length.should eq(2)
    collection.empty?.should be_false
    CrystalLLM::ToolCall::Collection.new.empty?.should be_true
  end

  it "keeps the Hash readers" do
    second, first = second_call, first_call
    collection = CrystalLLM::ToolCall::Collection.new({"call_b" => second, "call_a" => first})
    keys = [] of CrystalLLM::ToolCall::Collection::Key
    collection.each_key { |key| keys << key }

    collection.values.should eq([second, first])
    collection.keys.should eq(%w[call_b call_a])
    collection.key?("call_a").should be_true
    collection.has_key?("call_a").should be_true
    collection.key?("missing").should be_false
    collection.each_value.to_a.should eq([second, first])
    collection.each_key.to_a.should eq(%w[call_b call_a])
    keys.should eq(%w[call_b call_a])
    collection.transform_values(&.name).should eq({"call_b" => "second", "call_a" => "first"})
  end

  it "stores a call under an ID" do
    collection = CrystalLLM::ToolCall::Collection.new
    call = first_call

    collection["call_a"] = call
    collection[1] = second_call

    collection["call_a"].should be(call)
    collection.keys.should eq(["call_a", 1_i64])
  end

  it "leaves out calls by ID" do
    first = first_call
    collection = CrystalLLM::ToolCall::Collection.new({"call_b" => second_call, "call_a" => first})

    collection.except("call_b").to_a.should eq([first])
    collection.size.should eq(2)
  end

  it "equals an equivalent Hash or Collection" do
    second, first = second_call, first_call
    calls = {"call_b" => second, "call_a" => first}
    collection = CrystalLLM::ToolCall::Collection.new(calls)

    collection.should eq(calls)
    CrystalLLM::ToolCall::Collection.new.should eq({} of String => CrystalLLM::ToolCall)
    collection.should eq(CrystalLLM::ToolCall::Collection.new(calls))
    collection.should eq(CrystalLLM::ToolCall::Collection.new(collection))
    collection.should_not eq({"call_a" => first})
    collection.should_not eq({"call_b" => second, "call_a" => first_call})
    collection.should_not eq([second, first])
    collection.should_not be_nil
  end

  it "converts to a Hash the caller owns" do
    second, first = second_call, first_call
    collection = CrystalLLM::ToolCall::Collection.new({"call_b" => second, "call_a" => first})
    copy = collection.to_h
    copy.clear

    collection.to_h.should eq({"call_b" => second, "call_a" => first})
    collection.to_hash.size.should eq(2)
    collection.to_h { |id, call| {call.name, id} }.should eq({"second" => "call_b", "first" => "call_a"})
  end

  it "serializes to JSON as its calls by ID" do
    collection = CrystalLLM::ToolCall::Collection.new({"call_a" => first_call})

    collection.to_json.should eq(%({"call_a":{"id":"call_a","name":"first","arguments":{}}}))
  end

  it "returns the JSON-shaped Hash of its calls by ID as as_json" do
    collection = CrystalLLM::ToolCall::Collection.new({"call_a" => first_call})

    collection.as_json.should eq({"call_a" => JSON::Any.new(first_call.to_h)})
    collection.as_json.to_json.should eq(collection.to_json)
    CrystalLLM::ToolCall::Collection.new({0 => first_call}).as_json.keys.should eq(["0"])
  end

  it "prints one short line" do
    collection = CrystalLLM::ToolCall::Collection.new({"call_b" => second_call, "call_a" => first_call})

    collection.inspect.should eq(%(#<CrystalLLM::ToolCall::Collection calls: ["second", "first"]>))
  end
end
