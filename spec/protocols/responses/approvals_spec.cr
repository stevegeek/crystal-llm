# ported from spec/ruby_llm/protocols/responses/approvals_spec.rb @ ruby_llm 2.2.3
require "../responses_helper"

private def j(text : String) : JSON::Any
  ResponsesSpec.json(text)
end

private APPROVAL = %({"type": "mcp_approval_request", "id": "approval_1", "server_label": "docs", "name": "search",
                      "arguments": "{\\"query\\":\\"Ruby\\"}"})

private def approval(fields : String = "{}", *, without : String? = nil) : String
  item = j(APPROVAL).as_h.merge(j(fields).as_h)
  item.delete(without) if without
  item.to_json
end

private def parse(output : String) : CrystalLLM::Message
  ResponsesSpec.parse(j(%({"status": "completed", "output": #{output}})))
end

private def pending_request : CrystalLLM::ToolCall
  parse("[#{APPROVAL}]").tool_calls["approval_1"].not_nil!.with_id("invocation_1")
end

describe CrystalLLM::Protocols::Responses::Approvals do
  it "exposes pending server approval as a tool call while preserving raw history" do
    message = parse("[#{APPROVAL}]")
    call = message.tool_calls["approval_1"].not_nil!

    call.id.should be_nil
    call.provider_call_id.should eq("approval_1")
    call.name.should eq("search")
    call.arguments.should eq(j(%({"query": "Ruby"})).as_h)
    call.remote?.should be_true
    message.raw_content.should eq(j("[#{APPROVAL}]"))
    message.server_tool_calls.first.raw.should eq(j(APPROVAL))
  end

  it "accepts arguments already decoded by the provider" do
    message = parse("[#{approval(%({"arguments": {"query": "Ruby"}}))}]")

    message.tool_calls["approval_1"].not_nil!.arguments.should eq(j(%({"query": "Ruby"})).as_h)
  end

  it "identifies remote approvals independently of their provider label" do
    message = parse("[#{approval(without: "server_label")}]")

    message.tool_calls["approval_1"].not_nil!.remote?.should be_true
  end

  it "does not turn completed remote executions into pending local tools" do
    call = approval(%({"type": "mcp_call", "id": "remote_1", "output": "Ruby docs"}))
    message = parse("[#{call}]")

    message.tool_calls.should be_empty
    message.server_tool_calls.first.result.should eq("Ruby docs")
  end

  [true, false].each do |approved|
    it "replays the #{approved ? "approval" : "denial"} without a local function output" do
      protocol = ResponsesSpec.protocol
      response = protocol.tool_approval_response(pending_request, approved: approved)

      response.role.should eq("tool")
      response.tool_call_id.should eq("invocation_1")
      response.provider_call_id.should eq("approval_1")
      response.content.should eq(approved ? "Approved" : "Denied")
      protocol.render_tool_items(response).should eq(j(%([{"type": "mcp_approval_response",
        "approval_request_id": "approval_1", "approve": #{approved}}])).as_a)
    end
  end

  it "gives the provider the person's note as the reason for a denial" do
    protocol = ResponsesSpec.protocol
    response = protocol.tool_approval_response(pending_request, approved: false, note: "Not on this account")

    response.content.should eq("Not on this account")
    protocol.render_tool_items(response).should eq(j(%([{"type": "mcp_approval_response",
      "approval_request_id": "approval_1", "approve": false, "reason": "Not on this account"}])).as_a)
  end

  it "sends the decision as an input item of the next request" do
    protocol = ResponsesSpec.protocol
    request = parse("[#{APPROVAL}]")
    response = protocol.tool_approval_response(pending_request, approved: true)

    input = ResponsesSpec.render_payload([ResponsesSpec.user("Search the docs"), request, response])["input"]

    input.as_a.map { |item| item["type"]? || item["role"] }.should eq(%w[user mcp_approval_request
      mcp_approval_response])
  end

  it "preserves a streamed approval exactly once across repeated final events" do
    event = %({"type": "response.completed", "response": {"status": "completed", "output": [#{APPROVAL}]}})

    message = ResponsesSpec.accumulate([event, event])

    message.server_tool_calls.size.should eq(1)
    message.tool_calls.keys.should eq(["approval_1"])
    message.tool_calls["approval_1"].not_nil!.remote?.should be_true
    message.tool_calls["approval_1"].not_nil!.arguments.should eq(j(%({"query": "Ruby"})).as_h)
  end

  it "rejects a local call and a remote approval sharing one ID" do
    call = %({"type": "function_call", "call_id": "approval_1", "name": "search", "arguments": "{}"})

    expect_raises(CrystalLLM::Error, /Duplicate tool call ID in one response/) do
      parse("[#{APPROVAL}, #{call}]")
    end
  end

  it "reads an approval request without its id or its name as an invalid response" do
    expect_raises(KeyError) { parse("[#{approval(without: "id")}]") }
    expect_raises(KeyError) { parse("[#{approval(without: "name")}]") }
  end
end
