# ported from spec/ruby_llm/providers/xai/responses_spec.rb @ ruby_llm 2.3.0.

require "../../spec_helper"
require "../../support/xai_provider"
require "../../support/compatible_providers"

private USAGE = %({"input_tokens": 12540, "output_tokens": 486, "num_sources_used": 0,
  "num_server_side_tools_used": 3, "server_side_tool_usage_details": {
    "web_search_calls": 2, "x_search_calls": 0, "code_interpreter_calls": 1, "file_search_calls": 0,
    "mcp_calls": 0, "document_search_calls": 0, "image_generation_calls": 0}})

private def parse(body : String) : CrystalLLM::Message
  XAISpec.responses.parse_completion_body(JSON.parse(body), raw: nil).not_nil!
end

private def completed(response : String) : CrystalLLM::Chunk
  XAISpec.responses.build_chunk(XAISpec.json(%({"type": "response.completed", "response": #{response}})))
end

describe CrystalLLM::Providers::XAI::Responses do
  it "uses portable MCP server names and URLs" do
    aliases = XAISpec.responses.server_tool_aliases.not_nil!

    aliases["mcp"].should eq(CrystalLLM::Protocols::Responses::SERVER_TOOL_ALIASES["mcp"])
    aliases.keys.should eq(%w[web_search x_search code_execution code_interpreter image_generation
      file_search collections_search mcp])
    aliases["collections_search"].should eq(CrystalLLM::Protocols::Responses::SERVER_TOOL_ALIASES["file_search"])
  end

  it "asks for encrypted reasoning, which xAI returns only on request" do
    protocol = XAISpec.responses(XAISpec.model("grok-4.20-0309-reasoning"))

    payload = protocol.render([CompatSpec.user("Hello")], tools: CompatSpec.tools, temperature: nil)

    payload["include"].should eq(JSON.parse(%(["reasoning.encrypted_content"])))
  end

  it "brings its own tool search and sends document URLs as they stand" do
    XAISpec.responses.tool_search?.should be_false
    XAISpec.responses.document_urls?.should be_true
  end

  it "preserves collection source references alongside web citations" do
    source = "collections://collection_1/files/file_facts"
    message = parse(%({"status": "completed", "output": [], "citations": [#{source.to_json}, "https://ruby-lang.org"]}))

    message.citations.map { |citation| {citation.url, citation.source_index} }.should eq(
      [{source, 0}, {"https://ruby-lang.org", 1}])
  end

  it "preserves collection citations from completed streams" do
    source = "collections://collection_1/files/file_facts"
    chunk = completed(%({"status": "completed", "output": [], "citations": [#{source.to_json}]}))

    citation = chunk.citations.first
    citation.url.should eq(source)
    citation.source_index.should eq(0)
  end

  describe "server tool use" do
    it "names each tool that ran the way other providers do" do
      message = parse(%({"status": "completed", "output": [], "usage": #{USAGE}}))

      message.tokens.server_tool_use.should eq({"web_search_requests" => 2, "code_execution_requests" => 1})
    end

    it "counts the tools a completed stream reports" do
      chunk = completed(%({"status": "completed", "output": [], "usage": #{USAGE}}))

      chunk.tokens.server_tool_use.should eq({"web_search_requests" => 2, "code_execution_requests" => 1})
    end
  end

  describe "reported cost" do
    it "converts cost_in_usd_ticks into a reported cost in dollars" do
      message = parse(%({"status": "completed", "output": [],
        "usage": {"input_tokens": 10, "output_tokens": 5, "cost_in_usd_ticks": 2909000}}))

      message.tokens.reported_cost.not_nil!.should be_close(0.0002909, 1e-12)
      XAISpec.responses.usage_reported_cost(JSON.parse(%({"cost_in_usd_ticks": 2909000}))).not_nil!
        .should be_close(0.0002909, 1e-12)
    end

    it "leaves reported cost nil when ticks are absent" do
      parse(%({"status": "completed", "output": [], "usage": {"input_tokens": 10}})).tokens.reported_cost.should be_nil
    end

    it "reads the cost of a completed stream" do
      chunk = completed(%({"status": "completed", "output": [], "usage": {"input_tokens": 10,
        "cost_in_usd_ticks": 10000000000}}))

      chunk.tokens.reported_cost.should eq(1.0)
    end
  end

  it "completes a chat through the Responses endpoint" do
    body = %({"id": "resp_1", "status": "completed", "model": "grok-4.3",
      "output": [{"type": "message", "role": "assistant", "content": [{"type": "output_text", "text": "Hi"}]}],
      "usage": {"input_tokens": 3, "output_tokens": 1, "cost_in_usd_ticks": 100000}})

    XAISpec.with_server(FakeLLM.json(body)) do |provider, requests|
      message = provider.complete([OpenAISpec.user("Hello")], tools: OpenAISpec.tools, temperature: nil,
        model: XAISpec.model)

      message.content.should eq("Hi")
      message.tokens.reported_cost.not_nil!.should be_close(0.00001, 1e-12)
      requests.first.resource.should eq("/v1/responses")
      requests.first.headers["Authorization"].should eq("Bearer test-key")
    end
  end
end
