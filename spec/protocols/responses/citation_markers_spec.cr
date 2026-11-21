# ported from spec/ruby_llm/protocols/responses/citation_markers_spec.rb @ ruby_llm 2.2.3
require "../../spec_helper"

private MARKER = "\u{E200}cite\u{E202}turn0view0\u{E202}turn1view0\u{E201}"

private def strip(text : String) : String
  CrystalLLM::Protocols::Responses::CitationMarkers.strip(text).first
end

describe CrystalLLM::Protocols::Responses::CitationMarkers do
  it "removes whole markers and maps indices past them" do
    text, markers = CrystalLLM::Protocols::Responses::CitationMarkers.strip("A #{MARKER}B #{MARKER}C")

    text.should eq("A B C")
    [markers.shift(2), markers.shift(3 + MARKER.size), markers.shift(5 + (2 * MARKER.size))].should eq([2, 3, 5])
  end

  it "leaves text without markers alone" do
    strip("Plain answer").should eq("Plain answer")
  end

  it "drops stray marker characters" do
    text, markers = CrystalLLM::Protocols::Responses::CitationMarkers.strip("\u{E201}kept\u{E202}")

    text.should eq("kept")
    markers.shift(5).should eq(4)
  end

  it "drops a marker cut off at the end of the text" do
    strip("Done. \u{E200}cite\u{E202}turn0").should eq("Done.")
  end

  it "keeps the words after an opening character that never closes" do
    strip("Odd \u{E200}text here").should eq("Odd text here")
    strip("\u{E200}a \u{E200}b\u{E201}c").should eq("a bc")
  end

  it "keeps a word after an opening character that ends the text without a citation" do
    strip("Label \u{E200}report").should eq("Label report")
    strip("Done. \u{E200}ci").should eq("Done.")
  end

  it "keeps the text of a closed pair that holds no citation" do
    text, markers = CrystalLLM::Protocols::Responses::CitationMarkers.strip("Label \u{E200}report\u{E201} end")

    text.should eq("Label report end")
    markers.shift(8).should eq(7)
  end

  it "keeps a pair that has the shape of a marker but cites nothing" do
    strip("Label \u{E200}report\u{E202}draft\u{E201}").should eq("Label reportdraft")
    strip("Done. \u{E200}cite\u{E202}tu").should eq("Done.")
  end

  it "removes a citation with a line locator" do
    strip("Notes. \u{E200}cite\u{E202}turn0file0\u{E202}L8-L13\u{E201} End").should eq("Notes. End")
    strip("Cut \u{E200}cite\u{E202}turn0file0\u{E202}L8-").should eq("Cut")
  end

  it "removes a citation of an injected block, whose id has no turn" do
    strip("Held. \u{E200}cite\u{E202}block5\u{E201} End").should eq("Held. End")
  end

  it "keeps a closed pair whose reference is empty or not an id" do
    strip("A \u{E200}cite\u{E202}\u{E201} B").should eq("A cite B")
    strip("A \u{E200}cite\u{E202}two words\u{E201} B").should eq("A citetwo words B")
  end

  it "takes the space before a marker when punctuation, a space, or the end follows" do
    text, markers = CrystalLLM::Protocols::Responses::CitationMarkers.strip("urgent #{MARKER}. Next")

    text.should eq("urgent. Next")
    markers.shift(7 + MARKER.size).should eq(6)
    strip("one #{MARKER} two #{MARKER}").should eq("one two")
  end

  it "keeps the space before a marker when a word follows" do
    strip("one #{MARKER}two").should eq("one two")
  end

  it "keeps spaces that have no marker after them" do
    strip("Trailing space ").should eq("Trailing space ")
    strip("a , b").should eq("a , b")
  end

  it "takes the space before a marker across stream chunks" do
    stream = CrystalLLM::Protocols::Responses::CitationMarkers.new
    chunks = ["urgent #{MARKER[0, 3]}", MARKER[3..], "."].map { |chunk| stream.feed(chunk) }

    "#{chunks.join}#{stream.finish}".should eq("urgent.")
  end

  it "takes the space before a marker when the next chunk brings the punctuation" do
    stream = CrystalLLM::Protocols::Responses::CitationMarkers.new
    chunks = ["urgent #{MARKER}", ". Next"].map { |chunk| stream.feed(chunk) }

    chunks.should eq(["urgent", ". Next"])
  end

  it "sends a space that ends a chunk with no marker in that chunk" do
    CrystalLLM::Protocols::Responses::CitationMarkers.new.feed("Done. ").should eq("Done. ")
  end

  it "removes other markers built the same way" do
    strip("See \u{E200}filecite\u{E202}turn0file0\u{E201}.").should eq("See.")
  end

  it "stops holding text once it is longer than any marker" do
    markers = CrystalLLM::Protocols::Responses::CitationMarkers.new
    long = "x" * CrystalLLM::Protocols::Responses::CitationMarkers::MAX_LENGTH

    markers.feed("\u{E200}").should be_nil
    markers.feed(long).should eq(long)
    markers.finish.should be_nil
  end

  it "returns nil and empty text as they are" do
    markers = CrystalLLM::Protocols::Responses::CitationMarkers.new

    markers.feed(nil).should be_nil
    markers.feed("").should eq("")
    markers.shift(nil).should be_nil
  end
end
