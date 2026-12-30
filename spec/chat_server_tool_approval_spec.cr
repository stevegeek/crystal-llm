# ported from spec/ruby_llm/chat_server_tool_approval_spec.rb @ ruby_llm 2.3.0.
# ruby_llm stubs `complete` on an OpenAI Responses chat; here a provider
# that speaks the Responses protocol answers from a script instead. The
# examples that move the chat to Anthropic move it to the fake provider's
# bare protocol, which has no remote tool approvals either (other providers
# are not depended on here). Every upstream example is ported.

require "./spec_helper"
require "./support/chat_helpers"

module ChatServerToolApprovalSpec
  class_getter executions = [] of String

  class Responder < CrystalLLM::Provider
    protocol :responses, CrystalLLM::Protocols::Responses

    class_property replies = [] of CrystalLLM::Message
    class_property calls = 0

    def api_base : String
      "http://127.0.0.1:9/v1"
    end

    def headers : Hash(String, String)
      {} of String => String
    end

    def complete(messages : Array(CrystalLLM::Message), **options) : CrystalLLM::Message
      @@calls += 1
      @@replies.shift? || raise "The responder has no reply left"
    end
  end

  class Search < CrystalLLM::Tool
    def self.tool_name : String
      "search"
    end

    def execute
      ChatServerToolApprovalSpec.executions << "local"
      "local result"
    end
  end

  def self.remote_call : CrystalLLM::ToolCall
    CrystalLLM::ToolCall.new(id: "approval_1", name: "search", arguments: {"query" => JSON::Any.new("Ruby")},
      remote: true)
  end

  class_getter final_message : CrystalLLM::Message = CrystalLLM::Message.new(role: :assistant,
    content: "Ruby documentation")

  def self.chat : CrystalLLM::Chat
    ChatSpec.configure
    CrystalLLM::Provider.register(:responder, Responder)
    model = CrystalLLM::Model.new(FakeLLM.model("responder-1").to_h.merge({"provider" => JSON::Any.new("responder")}))
    CrystalLLM.config.model_registry_store = ChatSpec::RegistryStore.new(
      ChatSpec::MODELS.map { |id| FakeLLM.model(id) } + [model])
    CrystalLLM::Models.reset!
    Responder.calls = 0
    CrystalLLM.chat(model: "responder-1", protocol: :responses)
  end

  def self.stage(chat : CrystalLLM::Chat, *calls : CrystalLLM::ToolCall) : CrystalLLM::Message
    response = CrystalLLM::Message.new(role: :assistant, content: nil, tool_calls: calls.to_a)
    @@final_message = CrystalLLM::Message.new(role: :assistant, content: "Ruby documentation")
    Responder.replies = [response, final_message]
    chat.ask("Look up Ruby")
  end
end

describe CrystalLLM::Chat do
  before_each { ChatServerToolApprovalSpec.executions.clear }

  it "parks without trying to execute a remote approval request locally" do
    chat = ChatServerToolApprovalSpec.chat
    chat.with_tools(ChatServerToolApprovalSpec::Search)
    ChatServerToolApprovalSpec.stage(chat, ChatServerToolApprovalSpec.remote_call)

    (chat.waiting? && chat.pending_questions.any?(&.approval?)).should be_true
    chat.pending_questions.select(&.approval?).map(&.tool_call).should eq(chat.messages.last.tool_calls.values)
    ChatServerToolApprovalSpec.executions.should be_empty
    ChatServerToolApprovalSpec::Responder.calls.should eq(1)
  end

  [true, false].each do |approved|
    it "records a server #{approved ? "approval" : "denial"} exactly once without executing a same-name local tool" do
      chat = ChatServerToolApprovalSpec.chat
      chat.with_tools(ChatServerToolApprovalSpec::Search)
      ChatServerToolApprovalSpec.stage(chat, ChatServerToolApprovalSpec.remote_call)
      call = chat.pending_questions.find!(&.approval?).tool_call.not_nil!
      approved ? chat.approve(call) : chat.decline(call)

      chat.run_tools.run_tools
      decisions = chat.messages.select(&.tool_result?)
      decisions.size.should eq(1)
      decisions.first.raw_content.should eq(JSON.parse(
        [{type: "mcp_approval_response", approval_request_id: "approval_1", approve: approved}].to_json))
      ChatServerToolApprovalSpec.executions.should be_empty
      chat.complete.should be(ChatServerToolApprovalSpec.final_message)
    end

    it "raises a CrystalLLM error for a server #{approved ? "approval" : "denial"} after a move to another provider" do
      chat = ChatServerToolApprovalSpec.chat
      ChatServerToolApprovalSpec.stage(chat, ChatServerToolApprovalSpec.remote_call)
      chat.with_model("fake-1", provider: :fake, protocol: :bare)
      call = chat.pending_questions.find!(&.approval?).tool_call.not_nil!
      approved ? chat.approve(call) : chat.decline(call)

      expect_raises(CrystalLLM::Error, /Fake doesn't support remote tool approvals/) { chat.run_tools }
    end
  end

  it "runs local calls in a mixed round before parking for the server decision" do
    chat = ChatServerToolApprovalSpec.chat
    chat.with_tools(ChatServerToolApprovalSpec::Search)
    local_call = CrystalLLM::ToolCall.new(id: "local_1", name: "search")
    ChatServerToolApprovalSpec.stage(chat, ChatServerToolApprovalSpec.remote_call, local_call)
    response = chat.messages.find!(&.tool_call?)

    ChatServerToolApprovalSpec.executions.should eq(["local"])
    (chat.waiting? && chat.pending_questions.any?(&.approval?)).should be_true
    chat.approve(chat.pending_questions.find!(&.approval?))
    chat.complete

    ChatServerToolApprovalSpec.executions.should eq(["local"])
    chat.messages.select(&.tool_result?).map(&.tool_call_id).should eq(response.tool_calls.keys.reverse)
  end
end
