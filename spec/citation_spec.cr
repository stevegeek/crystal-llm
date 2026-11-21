# ported from spec/ruby_llm/citation_spec.rb @ ruby_llm 2.2.3.

require "./spec_helper"

private def full_citation : CrystalLLM::Citation
  CrystalLLM::Citation.new(
    url: "https://example.com", title: "Example", cited_text: "The grass is green.", text: "the grass is green",
    start_index: 28, end_index: 46, source_id: "file_facts", source_index: 0, start_page: 5, end_page: 5
  )
end

describe CrystalLLM::Citation do
  it "round-trips through to_h and from_h" do
    citation = full_citation

    citation.to_h.should eq(json_hash(<<-JSON))
      {"url": "https://example.com", "title": "Example", "cited_text": "The grass is green.",
       "text": "the grass is green", "start_index": 28, "end_index": 46, "source_id": "file_facts",
       "source_index": 0, "start_page": 5, "end_page": 5}
      JSON
    CrystalLLM::Citation.from_h(citation.to_h).should eq(citation)
  end

  it "builds from a Hash" do
    citation = CrystalLLM::Citation.from_h(json_hash(%({"url": "https://example.com", "start_index": 3})))

    citation.url.should eq("https://example.com")
    citation.start_index.should eq(3)
    citation.end_index.should be_nil
    citation.start_page.should be_nil
    citation.end_page.should be_nil
    citation.source_index.should be_nil
  end

  it "preserves file identities through JSON persistence" do
    citation = CrystalLLM::Citation.new(source_id: "file_facts", title: "facts.pdf")
    restored = CrystalLLM::Citation.from_h(JSON.parse(citation.to_h.to_json).as_h)

    restored.source_id.should eq("file_facts")
    restored.title.should eq("facts.pdf")
    restored.url.should be_nil
    restored.cited_text.should be_nil
    restored.text.should be_nil
    restored.should_not eq(CrystalLLM::Citation.new(source_id: "file_other", title: "facts.pdf"))
  end

  it "omits missing fields from to_h" do
    CrystalLLM::Citation.new(url: "https://example.com").to_h.should eq(json_hash(%({"url": "https://example.com"})))
  end

  it "compares by value" do
    citation = full_citation

    citation.should eq(full_citation)
    citation.hash.should eq(full_citation.hash)
    citation.should_not eq(CrystalLLM::Citation.new(url: "https://other.com"))
    (citation == "https://example.com").should be_false
    citation.eql?(full_citation).should be_true
    citation.eql?(CrystalLLM::Citation.new(url: "https://other.com")).should be_false
    citation.eql?("https://example.com").should be_false
  end

  it "inspects as one line" do
    full_citation.inspect.should eq(
      %(#<CrystalLLM::Citation url: "https://example.com", title: "Example", start_index: 28, end_index: 46>)
    )
  end
end
