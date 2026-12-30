# ported from spec/ruby_llm/content_filter_spec.rb @ ruby_llm 2.3.0.
# The examples that parse provider responses are in spec/protocols, but for
# "leaves out what carries no verdict".

require "./spec_helper"

describe CrystalLLM::ContentFilter do
  it "holds a verdict judged by severity" do
    filter = CrystalLLM::ContentFilter.new(source: :completion, category: "hate", severity: "medium", filtered: true)

    filter.source.should eq("completion")
    filter.category.should eq("hate")
    filter.severity.should eq("medium")
    filter.filtered?.should be_true
    filter.detected?.should be_nil
    filter.to_h.should eq(json_hash(
      %({"source": "completion", "category": "hate", "severity": "medium", "filtered": true})
    ))
  end

  it "holds a verdict judged as detected or not" do
    filter = CrystalLLM::ContentFilter.new(source: "prompt", category: :jailbreak, detected: false)

    filter.filtered?.should be_false
    filter.detected?.should be_false
    filter.to_h.should eq(json_hash(
      %({"source": "prompt", "category": "jailbreak", "filtered": false, "detected": false})
    ))
  end

  it "counts only true as filtered" do
    CrystalLLM::ContentFilter.new(source: nil, category: "hate", filtered: nil).filtered?.should be_false
  end

  it "rebuilds from a Hash" do
    data = json_hash(%({"source": "completion", "category": "protected_material_text", "filtered": false,
                        "detected": true}))
    filter = CrystalLLM::ContentFilter.from_h(data)

    filter.source.should eq("completion")
    filter.detected?.should be_true
    filter.to_h.should eq(data)
  end

  it "inspects as its verdict" do
    filter = CrystalLLM::ContentFilter.new(source: :prompt, category: "hate", severity: "safe")

    filter.inspect.should eq(
      %(#<CrystalLLM::ContentFilter source: "prompt", category: "hate", severity: "safe", filtered: false>)
    )
  end

  it "leaves out what carries no verdict" do
    body = JSON.parse(%({"content_filters": [{"source_type": "completion", "content_filter_results": {
      "custom_blocklists": [{"id": "names"}, "names"], "profanity": {"details": []}}}]}))

    CrystalLLM::Protocols::ChatCompletions::ContentFilters.parse_content_filters(body).should be_empty
  end

  it "has no verdicts by default, and leaves them out of to_h" do
    verdict = json_hash(%({"source": "completion", "category": "hate", "filtered": true}))
    message = CrystalLLM::Message.new(role: :assistant, content: "Hi", content_filters: [verdict])

    message.content_filters.first.filtered?.should be_true
    message.to_h.has_key?("content_filters").should be_false
    CrystalLLM::Message.new(role: :assistant, content: "Hi").content_filters.should be_empty
  end
end
