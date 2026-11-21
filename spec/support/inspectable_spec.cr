# ported from the Message-free part of spec/ruby_llm/support/inspectable_spec.rb @ ruby_llm 2.2.3.

require "../spec_helper"

private class SpecRecord
  include CrystalLLM::Support::Inspectable

  def initialize(@role : String, @content : String, @raw : Hash(String, String), @tags : Array(String))
  end

  def inspect_attributes
    {role: @role, content: @content, tags: @tags, missing: nil.as(String?)}
  end
end

describe CrystalLLM::Support::Inspectable do
  it "keeps #inspect to one short line without what is not declared" do
    record = SpecRecord.new("assistant", "word " * 50, {"body" => "x" * 10_000}, ["a"])
    record.inspect.size.should be < 200
    record.inspect.should contain(%(role: "assistant"))
    record.inspect.should_not contain("xxx")
  end

  it "truncates long values" do
    record = SpecRecord.new("assistant", "word " * 50, {} of String => String, ["a"])
    record.inspect.should contain(%(content: "#{("word " * 50)[0, 64]}..."))
  end

  it "makes pretty printing follow #inspect" do
    record = SpecRecord.new("user", "hi", {} of String => String, ["a"])
    record.pretty_inspect.should eq(record.inspect)
  end

  it "keeps the full dump reachable through #full_inspect" do
    record = SpecRecord.new("user", "hi", {"body" => "x" * 10_000}, ["a"])
    record.full_inspect.should contain("@raw")
    record.full_inspect.size.should be > 10_000
  end

  it "omits empty attributes" do
    SpecRecord.new("user", "", {} of String => String, [] of String).inspect.should eq(%(#<SpecRecord role: "user">))
  end
end
