# ported from spec/ruby_llm/search_results_spec.rb @ ruby_llm 2.3.0.

require "./spec_helper"

describe CrystalLLM::SearchResults do
  it "accepts a single result as keywords" do
    results = CrystalLLM::SearchResults.new(title: "Doc", url: "https://example.com", text: "Hello")

    results.results.should eq([json_hash(%({"title": "Doc", "url": "https://example.com", "text": "Hello"}))])
  end

  it "keeps an optional source_id that identifies the result" do
    with_id = CrystalLLM::SearchResults.new(title: "Doc", source_id: "doc/42", text: "Hello")
    without_id = CrystalLLM::SearchResults.new(title: "Doc", text: "Hello")

    with_id.results.should eq([json_hash(%({"title": "Doc", "source_id": "doc/42", "text": "Hello"}))])
    without_id.results.first.has_key?("source_id").should be_false
  end

  it "accepts multiple results, as arguments or as one Array" do
    results = CrystalLLM::SearchResults.new({title: "A", text: "one"}, {"title" => "B", "text" => "two"})
    listed = CrystalLLM::SearchResults.new([{title: "A", text: "one"}, {title: "B", text: "two"}])

    results.results.map(&.["title"].as_s).should eq(%w[A B])
    listed.results.should eq(results.results)
  end

  it "drops entries it does not know" do
    results = CrystalLLM::SearchResults.new(title: "Doc", text: "Hello", score: 0.9)

    results.results.first.keys.should eq(%w[title text])
  end

  it "requires at least one result with title and text" do
    expect_raises(ArgumentError, "SearchResults requires at least one result") { CrystalLLM::SearchResults.new }
    expect_raises(ArgumentError, "Search results require :title and :text") do
      CrystalLLM::SearchResults.new(title: "Doc")
    end
    expect_raises(ArgumentError) { CrystalLLM::SearchResults.new(text: "Hello") }
    expect_raises(ArgumentError) { CrystalLLM::SearchResults.new(JSON::Any.new("Doc")) }
  end

  it "serializes to the search_results JSON convention" do
    results = CrystalLLM::SearchResults.new(title: "Doc", url: "https://example.com", text: "Hello")

    JSON.parse(results.to_json).should eq(JSON.parse(
      %({"search_results": [{"title": "Doc", "url": "https://example.com", "text": "Hello"}]})
    ))
    results.to_h.keys.should eq([CrystalLLM::SearchResults::KEY])
  end

  describe ".from_content" do
    it "round-trips serialized search results" do
      original = CrystalLLM::SearchResults.new(
        {title: "A", url: "https://example.com/a", text: "one"},
        {title: "B", text: "two"}
      )

      parsed = CrystalLLM::SearchResults.from_content(original.to_json).not_nil!

      parsed.results.should eq(original.results)
    end

    it "returns nil for plain text" do
      CrystalLLM::SearchResults.from_content("just some tool output").should be_nil
      CrystalLLM::SearchResults.from_content(nil).should be_nil
      CrystalLLM::SearchResults.from_content("{not json").should be_nil
    end

    it "returns nil for unrelated JSON" do
      CrystalLLM::SearchResults.from_content(%({"weather":"sunny"})).should be_nil
      CrystalLLM::SearchResults.from_content(%({"search_results":[]})).should be_nil
      CrystalLLM::SearchResults.from_content(%({"search_results":["a"]})).should be_nil
      CrystalLLM::SearchResults.from_content(%({"search_results":[{"title":"A"}]})).should be_nil
    end
  end
end
