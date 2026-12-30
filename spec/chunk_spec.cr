# ported from spec/ruby_llm/chunk_spec.rb @ ruby_llm 2.3.0. The example that numbers the chunks
# of a chat's responses returns with Chat.

require "./spec_helper"

describe CrystalLLM::Chunk do
  it "is a Message" do
    chunk = CrystalLLM::Chunk.new(role: :assistant, content: "partial", finish_reason: "max_tokens")

    chunk.should be_a(CrystalLLM::Message)
    chunk.role.should eq("assistant")
    chunk.max_tokens?.should be_true
  end

  it "takes its index in the constructor" do
    CrystalLLM::Chunk.new(role: :assistant, content: "Hel", index: 3).index.should eq(3)
  end

  it "has no index outside a stream" do
    CrystalLLM::Chunk.new(role: :assistant, content: "text").index.should be_nil
  end

  it "takes an index later" do
    chunk = CrystalLLM::Chunk.new(role: :assistant, content: nil)

    chunk.index = 2

    chunk.index.should eq(2)
  end

  it "carries streamed tool calls by stream index" do
    fragment = CrystalLLM::ToolCall.new(id: "call_1", name: "lookup", arguments: %({"q":))
    chunk = CrystalLLM::Chunk.new(role: :assistant, content: nil, tool_calls: {0 => fragment})

    chunk.tool_calls.keys.should eq([0_i64])
    chunk.tool_calls["call_1"].should be(fragment)
    chunk.content.should eq("")
  end

  describe "#parsed" do
    it "parses its own content outside a stream" do
      CrystalLLM::Chunk.new(role: :assistant, content: %({"name": "Al)).parsed.should eq(JSON.parse(%({"name": "Al"})))
    end

    it "reads new content given to a copy" do
      stream = IO::Memory.new
      stream << %({"name": "Alice"})
      streamed = CrystalLLM::Chunk.new(role: :assistant, content: stream.to_s)
      streamed.answer_so_far(stream)

      copy = streamed.with_content(%({"name": "Bob"})).as(CrystalLLM::Chunk)
      copy.parsed.should eq(JSON.parse(%({"name": "Bob"})))
      streamed.parsed.should eq(JSON.parse(%({"name": "Alice"})))
    end

    it "shows only the answer up to the chunk when inspected in full" do
      stream = IO::Memory.new
      stream << %({"name": "Al)
      early = CrystalLLM::Chunk.new(role: :assistant, content: %({"name": "Al))
      early.answer_so_far(stream)
      stream << %(ice", "secret": "later"})

      early.full_inspect.should_not contain("later")
      early.parsed.should eq(JSON.parse(%({"name": "Al"})))
    end

    it "returns nil without text" do
      CrystalLLM::Chunk.new(role: :assistant, content: nil).parsed.should be_nil
    end
  end

  it "rebuilds from a Hash with its index" do
    chunk = CrystalLLM::Chunk.new(json_hash(%({"role": "assistant", "content": "Hel", "index": 1})))

    chunk.should be_a(CrystalLLM::Chunk)
    chunk.content.should eq("Hel")
    chunk.index.should eq(1)
  end
end
