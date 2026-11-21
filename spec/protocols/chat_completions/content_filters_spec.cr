# Crystal-only: ChatCompletions::ContentFilters.

require "../../spec_helper"

private alias ContentFilters = CrystalLLM::Protocols::ChatCompletions::ContentFilters

private def parse(body : String) : Array(CrystalLLM::ContentFilter)
  ContentFilters.parse_content_filters(JSON.parse(body))
end

private def summary(filter : CrystalLLM::ContentFilter)
  {filter.source, filter.category, filter.severity, filter.filtered?, filter.detected?}
end

describe CrystalLLM::Protocols::ChatCompletions::ContentFilters do
  it "reads the verdicts on the prompt and on the completion" do
    filters = parse(%({
      "prompt_filter_results": [{"prompt_index": 0, "content_filter_results": {
        "hate": {"filtered": false, "severity": "safe"},
        "jailbreak": {"filtered": true, "detected": true}}}],
      "choices": [{"content_filter_results": {"violence": {"filtered": true, "severity": "medium"}}}]}))

    filters.map { |filter| summary(filter) }.should eq([
      {"prompt", "hate", "safe", false, nil},
      {"prompt", "jailbreak", nil, true, true},
      {"completion", "violence", "medium", true, nil},
    ])
  end

  it "reads the list the Responses API reports, by its source" do
    filters = parse(%({"content_filters": [
      {"source_type": "prompt", "content_filter_results": {"sexual": {"filtered": false, "severity": "low"}}},
      {"source_type": "completion", "content_filter_results": {"self_harm": {"filtered": true, "severity": "high"}}},
      {"source_type": "tool", "content_filter_results": {"hate": {"filtered": true}}}]}))

    filters.map { |filter| summary(filter) }.should eq([
      {"prompt", "sexual", "low", false, nil},
      {"completion", "self_harm", "high", true, nil},
    ])
  end

  it "reads one verdict for each custom blocklist" do
    filters = parse(%({"choices": [{"content_filter_results": {"custom_blocklists": [
      {"id": "names", "filtered": true}, {"id": "places", "filtered": false}, "not a verdict"]}}]}))

    filters.map { |filter| {filter.category, filter.filtered?} }
      .should eq([{"custom_blocklists", true}, {"custom_blocklists", false}])
  end

  it "skips what is not a verdict, and is empty without any" do
    parse(%({"choices": [{"content_filter_results": {"error": {"code": "x"}, "hate": "unknown"}}]})).should be_empty
    parse(%({"prompt_filter_results": "none", "choices": []})).should be_empty
    parse("{}").should be_empty
  end
end
