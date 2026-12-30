# ported from spec/ruby_llm/support/inspectable_spec.rb @ ruby_llm 2.3.0.

require "../spec_helper"
require "../support/chat_helpers"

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

  it "keeps Message#inspect to one short line without the raw payload" do
    message = CrystalLLM::Message.new(role: :assistant, content: "word " * 50, model: "gpt-5", input_tokens: 10,
      output_tokens: 20, raw: CrystalLLM::Transport::Response.new(status: 200, body: "x" * 10_000))

    message.inspect.size.should be < 200
    message.inspect.should contain(%(role: "assistant"))
    message.inspect.should contain(%(model: "gpt-5"))
    message.inspect.should_not contain("xxx")
  end

  it "summarizes a Chat without dumping the transcript" do
    ChatSpec.script
    chat = ChatSpec.scripted_chat
    chat.add_message(CrystalLLM::Message.new(role: :assistant, content: "word " * 50))

    chat.inspect.should eq(%(#<CrystalLLM::Chat model: "scripted-1", provider: "scripted", messages: 1>))
  end

  it "summarizes an Embedding as dimensions, not floats" do
    CrystalLLM::Embedding.new(vectors: Array.new(1536, 0.1), model: "text-embedding-3-small").inspect
      .should eq(%(#<CrystalLLM::Embedding model: "text-embedding-3-small", dimensions: 1536>))
  end

  it "summarizes a Rerank as its model and result count" do
    result = CrystalLLM::Rerank::Result.new(index: 0, document: "Ruby", score: 0.9)

    CrystalLLM::Rerank.new(results: [result], model: "rerank-v3.5").inspect
      .should eq(%(#<CrystalLLM::Rerank model: "rerank-v3.5", results: 1>))
  end
end
