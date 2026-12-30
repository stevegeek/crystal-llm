# ported from spec/ruby_llm/protocol/paused_turns_spec.rb @ ruby_llm 2.3.0

require "../spec_helper"

# Merges the segments of a turn, as `complete` does once it ends.
private class PausedTurnsSpecProtocol < CrystalLLM::Protocols::Responses
  include CrystalLLM::Protocol::PausedTurns

  def merge(*segments : CrystalLLM::Message) : CrystalLLM::Message
    merge_turn_segments(segments.to_a)
  end

  # Until the Responses protocol continues paused turns itself.
  {% unless CrystalLLM::Protocols::Responses.ancestors.includes?(CrystalLLM::Protocol::PausedTurns) %}
    private def segment_raw_content(segment : CrystalLLM::Message) : JSON::Any
      JSON.parse([{role: "assistant", content: [{type: "output_text", text: segment.content}]}].to_json)
    end
  {% end %}
end

private def merge(*segments : CrystalLLM::Message) : CrystalLLM::Message
  config = CrystalLLM::Configuration.new
  config.openai_api_key = "test"
  PausedTurnsSpecProtocol.new(CrystalLLM::Providers::OpenAI.new(config)).merge(*segments)
end

private def segment(content : String? = nil, **attributes) : CrystalLLM::Message
  CrystalLLM::Message.new(**attributes, role: :assistant, content: content, finish_reason: "pause_turn")
end

describe CrystalLLM::Protocol::PausedTurns do
  it "returns a turn that never paused as it is" do
    message = segment("Done")

    merge(message).should be(message)
  end

  it "keeps no thinking text when the segments thought without showing it" do
    merged = merge(segment(thinking: CrystalLLM::Thinking.build(text: nil, signature: "a")),
      segment(thinking: CrystalLLM::Thinking.build(text: nil, signature: "b")))

    merged.thinking.should be_nil
  end

  it "keeps the signed thinking of the one segment that thought" do
    thinking = CrystalLLM::Thinking.build(text: "Checking stock", signature: "sig_1")

    merged = merge(segment(thinking: thinking), segment("Done")).thinking.not_nil!

    {merged.text, merged.signature}.should eq({"Checking stock", "sig_1"})
  end

  it "keeps the content filter verdicts of every segment" do
    verdict = CrystalLLM::ContentFilter.new(source: "completion", category: "hate", severity: "medium", filtered: true)

    merged = merge(segment("A"), segment("", content_filters: [verdict]))

    merged.content_filters.map(&.category).should eq(["hate"])
  end

  it "leaves a citation without a position where it is" do
    citation = CrystalLLM::Citation.new(title: "ruby.pdf")

    merged = merge(segment("Ruby. "), segment("Yes.", citations: [citation]))

    merged.citations.map(&.to_h).should eq([citation.to_h])
  end

  it "keeps no raw content when no segment has any" do
    merged = merge(segment("A"), segment("B"))

    merged.raw_content.should be_nil
    merged.tool_calls.should be_empty
  end

  it "keeps the tool calls a later segment makes" do
    call = CrystalLLM::ToolCall.new(id: "call_1", name: "get_inventory", arguments: json_hash(%({"sku": "sku_123"})))

    merged = merge(segment("Checking. "), segment(tool_calls: {"call_1" => call}))

    merged.tool_calls.values.map(&.name).should eq(["get_inventory"])
  end

  it "renders the items of a segment without raw content beside the raw items of the others" do
    item = %({"type": "program_output", "call_id": "call_prog_123", "result": "{}", "status": "completed"})

    merged = merge(segment(raw_content: JSON.parse("[#{item}]")), segment("No shortage."))

    merged.raw_content.should eq(JSON.parse(%([#{item},
      {"role": "assistant", "content": [{"type": "output_text", "text": "No shortage."}]}])))
  end
end
