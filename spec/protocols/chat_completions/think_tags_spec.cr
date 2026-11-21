# ported from spec/ruby_llm/protocols/chat_completions/think_tags_spec.rb @ ruby_llm 2.2.3.

require "../../spec_helper"

private alias ThinkTags = CrystalLLM::Protocols::ChatCompletions::ThinkTags

private def stream(pieces : Array(String)) : {String, String}
  splitter = ThinkTags.new
  parts = pieces.map { |piece| splitter.feed(piece) } << splitter.finish
  {parts.compact_map(&.[0]).join, parts.compact_map(&.[1]).join}
end

private def split(text : String) : {String?, String?}
  content, thinking, _offset = ThinkTags.split(text)
  {content, thinking}
end

private def chars(text : String) : Array(String)
  text.chars.map(&.to_s)
end

describe CrystalLLM::Protocols::ChatCompletions::ThinkTags do
  it "splits a leading block from the answer" do
    split("<think>reasoning</think>\nanswer").should eq({"answer", "reasoning"})
  end

  it "counts the characters removed before the answer" do
    ThinkTags.split(" <think>é</think>\nanswer")[2].should eq(18)
    ThinkTags.split("<think>unclosed")[2].should eq(15)
    ThinkTags.split("plain")[2].should eq(0)
  end

  it "allows whitespace before the opening tag" do
    split(" \n<think>reasoning</think>answer").should eq({"answer", "reasoning"})
  end

  it "leaves a block after other text in the content" do
    text = "Example:\n<think>x</think> is a tag"

    split(text).should eq({text, nil})
  end

  it "treats an unclosed block as thinking" do
    split("<think>cut off reasoning").should eq({nil, "cut off reasoning"})
  end

  it "ends the block at the first closing tag of nested tags" do
    split("<think>a<think>b</think>c</think>d").should eq({"c</think>d", "a<think>b"})
  end

  it "splits only the first of repeated blocks" do
    split("<think>a</think>b<think>c</think>").should eq({"b<think>c</think>", "a"})
  end

  it "keeps an opening tag without its bracket as content" do
    split("<think").should eq({"<think", nil})
    split("<thinking>x</thinking>y").should eq({"<thinking>x</thinking>y", nil})
  end

  it "matches tags case-sensitively" do
    split("<THINK>x</THINK>y").should eq({"<THINK>x</THINK>y", nil})
    split("<think>x</THINK>y").should eq({nil, "x</THINK>y"})
  end

  it "leaves content alone after more than 64 bytes of leading whitespace" do
    text = "#{" " * 65}<think>x</think>y"

    split(text).should eq({text, nil})
    stream(chars(text)).should eq({text, ""})
  end

  it "never raises on malformed bytes" do
    broken = String.new(Bytes[0xFF, 0xFE])

    split("<think>#{broken}</think> #{broken}").should eq({broken, broken})
    stream(["<thi", broken, "nk>"]).should eq({"<thi#{broken}nk>", ""})
  end

  it "agrees with itself however the content is cut" do
    text = " <think>a</think b</think>\n\n answer </think> <think>"
    content, thinking = split(text)

    (1..text.size).each do |size|
      stream(chars(text).each_slice(size).map(&.join).to_a).should eq({content.to_s, thinking.to_s})
    end
  end

  it "handles a closing tag split across chunks" do
    stream(["<thi", "nk>reason", "ing</th", "ink>\nans", "wer"]).should eq({"answer", "reasoning"})
  end

  it "streams thinking as it arrives instead of waiting for the closing tag" do
    splitter = ThinkTags.new
    splitter.feed("<think>")
    emitted = ""

    ('a'..'z').each { |letter| emitted += splitter.feed(letter.to_s)[1].to_s }

    emitted.should eq(('a'..'z').join)
  end

  it "holds back no more than a partial tag and the leading whitespace" do
    text = "#{" " * 64}<think>#{"reasoning " * 100}</think>#{"answer " * 100}"
    splitter = ThinkTags.new
    fed = 0
    emitted = 0

    text.each_char do |char|
      content, thinking = splitter.feed(char.to_s)
      fed += 1
      emitted += content.to_s.bytesize + thinking.to_s.bytesize
      (fed - emitted).should be <= 64 + ThinkTags::OPEN.bytesize + ThinkTags::CLOSE.bytesize
    end
  end

  it "splits a 10 MB answer" do
    answer = "x" * (10 * 1024 * 1024)

    split("<think>short</think>#{answer}").should eq({answer, "short"})
    split("<think>#{answer}").should eq({nil, answer})
    split(answer)[0].should be(answer)
  end

  it "streams one-byte chunks in linear time" do
    time = ->(size : Int32) do
      pieces = chars("<think>#{"r" * size}</think>#{"a" * size}")
      Time.measure { stream(pieces) }.total_seconds
    end
    time.call(10_000)

    small = Array.new(3) { time.call(20_000) }.min
    large = Array.new(3) { time.call(160_000) }.min

    (large / small).should be < 24
  end
end
