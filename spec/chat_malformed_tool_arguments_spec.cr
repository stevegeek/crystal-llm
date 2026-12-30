# ported from spec/ruby_llm/chat_malformed_tool_arguments_spec.rb @ ruby_llm 2.3.0.
# ruby_llm stubs `provider.tool_approval_response`; here the fake
# protocol answers it, and its refusal records what it was asked.

require "./spec_helper"
require "./support/chat_helpers"

module ChatMalformedToolArgumentsSpec
  class_getter events = [] of {String, String}
  class_getter requests = [] of Array({String, String})
  class_getter responses = [] of CrystalLLM::Message

  class Echo < CrystalLLM::Tool
    description "Echoes the given text"
    parameter :text, description: "Text to echo"

    def name : String
      "echo"
    end

    def execute(text : String)
      ChatMalformedToolArgumentsSpec.events << {"executed", text}
      text
    end
  end

  class ApprovedEcho < Echo
    requires_approval
  end

  def self.chat : CrystalLLM::Chat
    reply = Proc(ChatSpec::Call, CrystalLLM::Message).new do |call|
      requests << call.messages.map { |message| {message.role, message.content.to_s} }
      responses.shift? || answer("Done")
    end
    ChatSpec.script(Array.new(5) { reply.as(ChatSpec::Reply) })
    ChatSpec.scripted_chat.with_tools(Echo)
  end

  def self.answer(content : String) : CrystalLLM::Message
    CrystalLLM::Message.new(role: :assistant, content: content, input_tokens: 1, output_tokens: 1)
  end

  def self.malformed_call(id : String = "call_1", text : String = %({"text":"hel)) : CrystalLLM::Message
    CrystalLLM::Message.new(role: :assistant, content: "", input_tokens: 1, output_tokens: 1,
      tool_calls: [CrystalLLM::ToolCall.new(id: id, name: "echo", malformed_arguments: text)])
  end

  def self.tool_results(chat : CrystalLLM::Chat) : Array(String?)
    chat.messages.select(&.tool_result?).map(&.content)
  end
end

describe CrystalLLM::Chat do
  before_each do
    ChatMalformedToolArgumentsSpec.events.clear
    ChatMalformedToolArgumentsSpec.requests.clear
    ChatMalformedToolArgumentsSpec.responses.clear
  end

  it "answers the call with the parse error without running the tool, then asks the model again" do
    chat = ChatMalformedToolArgumentsSpec.chat
    instrumented = [] of String
    CrystalLLM.config.instrumenter = CrystalLLM::ProcInstrumenter.new { |name, _payload| instrumented << name }
    events = ChatMalformedToolArgumentsSpec.events
    chat.before_tool_call { |call| events << {"before_tool_call", call.name} }
    chat.after_message { |message| events << {"after_message", message.role} }
    ChatMalformedToolArgumentsSpec.responses << ChatMalformedToolArgumentsSpec.malformed_call

    response = chat.ask("Echo hello")

    response.content.should eq("Done")
    results = ChatMalformedToolArgumentsSpec.tool_results(chat)
    results.size.should eq(1)
    results.first.to_s.should start_with("{\"error\":\"The arguments for echo were not valid JSON (")
    results.first.to_s.should end_with(%(Call echo again with a JSON object."}))
    events.should eq([{"after_message", "assistant"}, {"after_message", "tool"}, {"after_message", "assistant"}])
    ChatMalformedToolArgumentsSpec.requests.last.map(&.first).should eq(%w[user assistant tool])
    instrumented.should_not contain("tool_call.crystal_llm")
  end

  it "says when the arguments were JSON but not an object" do
    chat = ChatMalformedToolArgumentsSpec.chat
    ChatMalformedToolArgumentsSpec.responses << ChatMalformedToolArgumentsSpec.malformed_call(text: %(["hello"]))

    chat.ask("Echo hello")

    ChatMalformedToolArgumentsSpec.tool_results(chat).should eq(
      [%({"error":"The arguments for echo were not a JSON object. Call echo again with a JSON object."})])
  end

  it "never asks for approval of a call that will not run" do
    chat = ChatMalformedToolArgumentsSpec.chat
    chat.with_tools(nil).with_tools(ChatMalformedToolArgumentsSpec::ApprovedEcho)
    ChatMalformedToolArgumentsSpec.responses << ChatMalformedToolArgumentsSpec.malformed_call

    chat.ask("Echo hello")

    chat.complete?.should be_true
    chat.pending_questions.select(&.approval?).should be_empty
    ChatMalformedToolArgumentsSpec.tool_results(chat).first.to_s.should contain("were not valid JSON")
    ChatMalformedToolArgumentsSpec.events.should be_empty
  end

  it "runs the well-formed calls of the same response" do
    chat = ChatMalformedToolArgumentsSpec.chat
    good = CrystalLLM::ToolCall.new(id: "call_2", name: "echo", arguments: {"text" => JSON::Any.new("hi")})
    bad = ChatMalformedToolArgumentsSpec.malformed_call.tool_calls.first
    response = CrystalLLM::Message.new(role: :assistant, content: "", input_tokens: 1, output_tokens: 1,
      tool_calls: [bad, good])
    ChatMalformedToolArgumentsSpec.responses << response

    chat.ask("Echo twice")

    ChatMalformedToolArgumentsSpec.events.should eq([{"executed", "hi"}])
    chat.messages.select(&.tool_result?).map(&.provider_call_id.to_s).sort.should eq(%w[call_1 call_2])
  end

  it "refuses a remote call whose arguments are malformed without asking" do
    chat = ChatMalformedToolArgumentsSpec.chat
    remote = CrystalLLM::ToolCall.new(id: "approval_1", name: "search", malformed_arguments: %({"q":), remote: true)
    ChatMalformedToolArgumentsSpec.responses << CrystalLLM::Message.new(role: :assistant, content: "",
      tool_calls: [remote])

    chat.ask("Search")

    refusal = chat.messages.find!(&.tool_result?)
    refusal.raw_content.should eq(JSON.parse(%({"type":"approval","id":"approval_1","approved":false,"note":null})))
    chat.complete?.should be_true
  end
end
