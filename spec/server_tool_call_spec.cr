# ported from spec/ruby_llm/server_tool_call_spec.rb @ ruby_llm 2.2.3.

require "./spec_helper"

describe CrystalLLM::ServerToolCall do
  it "keeps search suggestions out of the hash it is stored as" do
    call = CrystalLLM::ServerToolCall.new(type: "google_search", input: json_hash(%({"queries": ["crystal"]})),
      raw: json_hash(%({"webSearchQueries": ["crystal"]})), search_suggestions: "<div>Crystal</div>")

    call.search_suggestions.should eq("<div>Crystal</div>")
    call.to_h.should eq(json_hash(
      %({"type": "google_search", "input": {"queries": ["crystal"]}, "raw": {"webSearchQueries": ["crystal"]}})
    ))
    CrystalLLM::ServerToolCall.from_h(call.to_h).search_suggestions.should be_nil
  end

  it "rebuilds a stored call with its payloads as they were stored" do
    stored = json_hash(<<-JSON)
      {"type": "web_search_call", "id": "ws_1", "name": "web_search", "input": {"query": "crystal"},
       "result": [{"url": "https://crystal-lang.org"}],
       "raw": {"type": "web_search_call", "action": {"query": "crystal"}}}
      JSON

    call = CrystalLLM::ServerToolCall.from_h(stored)

    call.type.should eq("web_search_call")
    call.id.should eq("ws_1")
    call.name.should eq("web_search")
    call.input.should eq(JSON.parse(%({"query": "crystal"})))
    call.result.should eq(JSON.parse(%([{"url": "https://crystal-lang.org"}])))
    call.raw.should eq(JSON.parse(%({"type": "web_search_call", "action": {"query": "crystal"}})))
    call.to_h.should eq(stored)
  end

  it "inspects as one line" do
    call = CrystalLLM::ServerToolCall.new(type: "server_tool_use", name: "web_search", id: "srv_1",
      raw: JSON.parse(%({"type": "server_tool_use"})))

    call.inspect.should eq(%(#<CrystalLLM::ServerToolCall type: "server_tool_use", name: "web_search", id: "srv_1">))
  end
end
