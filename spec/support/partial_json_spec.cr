# ported from spec/ruby_llm/support/partial_json_spec.rb @ ruby_llm 2.3.0
#
# Not ported: "returns nil for text in an encoding that is not
# ASCII-compatible", as Crystal Strings are UTF-8. "reads as deep as
# JSON.parse" checks the depth itself: Crystal's parser has its own limit.
require "../spec_helper"

private def parse(text : String) : JSON::Any?
  CrystalLLM::Support::PartialJSON.parse(text)
end

private def json(text : String) : JSON::Any
  JSON.parse(text)
end

describe CrystalLLM::Support::PartialJSON do
  it "parses complete JSON like JSON.parse" do
    text = %({"name": "Alice", "tags": ["a", "b"], "age": 30, "score": -1.5e2, "ok": true, "none": null})

    parse(text).should eq(json(text))
    parse("  #{text}\n").should eq(json(text))
  end

  it "returns nil before a value starts" do
    ["", "  ", "tr"].each { |text| parse(text).should be_nil }
  end

  it "closes an open object, array, and string" do
    parse(%({"steps": ["Mix the flour", "Add the e)).should eq(json(%({"steps": ["Mix the flour", "Add the e"]})))
  end

  it "returns an empty object for an object that just opened" do
    parse("{").should eq(json("{}"))
    parse("[").should eq(json("[]"))
    parse(%({"a": {}, "b": [])).should eq(json(%({"a": {}, "b": []})))
  end

  it "leaves out a key whose value has not started" do
    [%({"name": "Alice", "ag), %({"name": "Alice", "age"), %({"name": "Alice", "age":), %({"name": "Alice",)].each do |text|
      parse(text).should eq(json(%({"name": "Alice"})))
    end
  end

  it "keeps the digits of a number that has arrived" do
    parse(%({"age": 3)).should eq(json(%({"age": 3})))
    parse(%({"price": 4.)).should eq(json(%({"price": 4})))
    parse(%({"price": 4.5e)).should eq(json(%({"price": 4.5})))
    parse(%({"delta": -)).should eq(json("{}"))
  end

  it "returns nil for an exponent right after a decimal point" do
    ["1.e2", "1.e", %({"a": 1.e2), "[1.e"].each { |text| parse(text).should be_nil }
    ["1.", "1e", "1.5e+", "1E2"].map { |text| parse(text) }.should eq([1, 1, 1.5, 100.0])
  end

  it "leaves out a literal half written" do
    parse(%({"ok": tr)).should eq(json("{}"))
    parse("[1, nu").should eq(json("[1]"))
  end

  it "reads nested containers that are still open" do
    parse(%({"recipe": {"steps": [{"text": "Whisk", "minutes": 2}, {"text": "Fr))
      .should eq(json(%({"recipe": {"steps": [{"text": "Whisk", "minutes": 2}, {"text": "Fr"}]}})))
  end

  it "decodes escapes and drops one cut off part way" do
    parse(%q({"quote": "She said \"hi\" \u00e9)).try(&.["quote"]).should eq(%(She said "hi" é))
    parse(%q({"path": "C:\\)[0..-2]).try(&.["path"]).should eq("C:")
    parse(%q({"emoji": "\u00)).try(&.["emoji"]).should eq("")
    parse(%q({"emoji": "x\ud83d)).try(&.["emoji"]).should eq("x")
    parse(%q({"emoji": "x\ud83d\ude)).try(&.["emoji"]).should eq("x")
    parse(%q({"emoji": "x\ud83d\ude00)).try(&.["emoji"]).should eq("x😀")
  end

  it "keeps an escaped backslash at the end of a string" do
    parse(%({"path": "C:) + "\\\\").try(&.["path"]).should eq("C:\\")
    parse(%({"path": "C:) + "\\\\u12").try(&.["path"]).should eq("C:\\u12")
  end

  it "reads as deep as its limit and returns nil beyond" do
    parse("#{"[" * 100}1").should eq(json("#{"[" * 100}1#{"]" * 100}"))
    parse("[" * 101).should be_nil
    parse("[" * 10_000).should be_nil
  end

  it "counts depth by nesting, not by containers seen" do
    parse("[#{"[], " * 150}1]").try(&.size).should eq(151)
  end

  it "skips only JSON whitespace between tokens" do
    parse("{\"a\":\t\r\n 1}").should eq(json(%({"a": 1})))
    parse("{\"a\":\f1}").should be_nil
    parse("{\"a\":\v1}").should be_nil
  end

  it "returns nil for text that is not JSON" do
    ["Sure! Here it is", %({"a": 1}}), %({"a" 1), "{1: 2", "[1 2", "[1.]", "[tx", "[tr]", "[@"].each do |text|
      parse(text).should be_nil
    end
  end

  it "returns nil for text that starts a value with a non-ASCII character" do
    ["écrit", "😀 Here it is", %({"a": é), "[é", "{é"].each { |text| parse(text).should be_nil }
  end

  it "returns nil for text that is not valid UTF-8" do
    ["\xC3", "{\"name\": \"Zo\xC3", "  \xFF"].each { |text| parse(text).should be_nil }
  end

  it "keeps non-ASCII characters inside strings" do
    parse(%({"name": "Zoé", "note": "café 😀)).should eq(json(%({"name": "Zoé", "note": "café 😀"})))
  end
end
