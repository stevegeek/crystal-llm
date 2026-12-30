# ported from spec/ruby_llm/protocols/responses/chat_background_calls_spec.rb @ ruby_llm 2.3.0
require "../responses_helper"

private class RunTests < ResponsesSpec::Tool
  def background? : Bool
    true
  end
end

private def run_tests(**options) : CrystalLLM::Tool
  RunTests.new("run_tests", "Runs the test suite", **options)
end

private def call(id : String, raw_content : String? = nil) : CrystalLLM::Message
  CrystalLLM::Message.new(role: "assistant", content: "",
    tool_calls: {id => CrystalLLM::ToolCall.new(id: id, name: "run_tests")},
    raw_content: raw_content.try { |raw| ResponsesSpec.json(raw) })
end

private def result(id : String, content : String, finish_reason : String? = nil) : CrystalLLM::Message
  CrystalLLM::Message.new(role: "tool", content: content, tool_call_id: id, finish_reason: finish_reason)
end

private def started(id : String = "call_1") : CrystalLLM::Message
  result(id, "Started.", "background")
end

describe CrystalLLM::Protocols::Responses::Chat do
  it "declares a background tool as async" do
    protocol = ResponsesSpec.protocol

    protocol.render_tools(ResponsesSpec.tools(run_tests), background: true).first["async"].should eq(true)
    protocol.render_tools(ResponsesSpec.tools(run_tests)).first.as_h.has_key?("async").should be_false
  end

  it "declares background tools as async in a request to OpenAI only" do
    elsewhere = ResponsesSpec.render_payload([ResponsesSpec.user("hi")], tools: ResponsesSpec.tools(run_tests),
      protocol: ResponsesSpec.plain_protocol)
    openai = ResponsesSpec.render_payload([ResponsesSpec.user("hi")], tools: ResponsesSpec.tools(run_tests))

    openai["tools"][0]["async"].should eq(true)
    elsewhere["tools"][0].as_h.has_key?("async").should be_false
  end

  it "declares a background tool in a namespace as async" do
    group = ResponsesSpec.protocol.render_tools(ResponsesSpec.tools(run_tests(namespace: "ci")), background: true).first

    group["tools"][0]["async"].should eq(true)
  end

  it "replays a running call as an ordinary call and result where results cannot come later" do
    input = ResponsesSpec.plain_protocol.render_conversation([call("call_1"), started])

    input.map(&.["type"]).should eq(%w[function_call function_call_output])
    input.first.as_h.has_key?("async").should be_false
  end

  it "replays a background call as async, without the result that says it runs, and its result later" do
    input = ResponsesSpec.protocol.render_conversation([
      ResponsesSpec.user("Run the tests"), call("call_1"), started,
      CrystalLLM::Message.new(role: "assistant", content: "The tests are running."), result("call_1", "227 passed"),
    ])

    input.map { |item| item["type"]? || item["role"] }.should eq(%w[user function_call assistant function_call_output])
    input[1]["call_id"].should eq("call_1")
    input.map(&.["async"]?).should eq([nil, true, nil, nil])
    input.last["call_id"].should eq("call_1")
    input.last["output"].should eq("227 passed")
  end

  it "leaves the other calls as they are" do
    input = ResponsesSpec.protocol.render_conversation([call("call_1"), started, call("call_2"),
                                                        result("call_2", "found")])

    input.select(&.["type"].==("function_call")).map(&.["async"]?).should eq([true, nil])
  end

  it "marks a background call replayed from its raw output items as async" do
    raw = %([{"type": "function_call", "call_id": "call_1", "name": "run_tests", "arguments": "{}"}])

    input = ResponsesSpec.protocol.render_conversation([call("call_1", raw), started])

    input.should eq(ResponsesSpec.json(%([{"type": "function_call", "call_id": "call_1", "name": "run_tests",
      "arguments": "{}", "async": true}])).as_a)
  end

  it "takes results later on OpenAI only" do
    ResponsesSpec.protocol.background_tool_calls?.should be_true
    ResponsesSpec.plain_protocol.background_tool_calls?.should be_false
  end
end
