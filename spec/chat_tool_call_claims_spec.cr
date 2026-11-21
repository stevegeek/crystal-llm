# ported from spec/ruby_llm/chat_tool_call_claims_spec.rb @ ruby_llm 2.2.3.
# ruby_llm drives these through `ActiveRecord::ChatToolCallState` over a
# stubbed record; here `ClaimingState`, a `Chat::ToolCallState` subclass,
# stands in for it, keeping the claims the record would refuse and the calls
# it reports running, as that state does.

require "./spec_helper"
require "./support/chat_helpers"

module ChatToolCallClaimsSpec
  class_getter executions = [] of String

  class Charge < CrystalLLM::Tool
    requires_approval

    def name : String
      "charge_card"
    end

    def execute
      ChatToolCallClaimsSpec.executions << "charged"
      "charged"
    end
  end

  class LongCharge < Charge
    max_run_time 90
  end

  # A persisted state over a record whose claims the given block answers.
  class ClaimingState < CrystalLLM::Chat::ToolCallState
    getter leases = [] of Hash(String?, Int32 | Float64)
    @contested = [] of String?

    def initialize(@running : Bool = false, &@claimer : Hash(CrystalLLM::ToolCall, Int32 | Float64) -> Array(String?))
    end

    def claim(requested : Array(String?), *, executing : Array(String?) = [] of String?,
              & : -> Hash(CrystalLLM::ToolCall, Int32 | Float64)) : Array(String?)
      @contested = [] of String?
      requested_leases = yield
      @leases << requested_leases.transform_keys(&.id)
      claimed = @claimer.call(requested_leases)
      @contested = requested - claimed
      claimed
    end

    def running_elsewhere?(tool_call : CrystalLLM::ToolCall) : Bool
      @contested.includes?(tool_call.id) && @running
    end
  end

  # A state that remembers an approval of charge_card, as another process
  # recorded it.
  class RememberingState < CrystalLLM::Chat::ToolCallState
    def remembered?(call : CrystalLLM::ToolCall) : Bool
      call.name == "charge_card"
    end
  end

  def self.refusing_claims(running : Bool = false) : ClaimingState
    ClaimingState.new(running) { |_leases| [] of String? }
  end

  def self.recording_leases : ClaimingState
    ClaimingState.new { |requested| requested.keys.map(&.id) }
  end

  def self.asking_chat(state : CrystalLLM::Chat::ToolCallState, tool = Charge) : CrystalLLM::Chat
    ChatSpec.script
    chat = ChatSpec.scripted_chat.with_tools(tool)
    chat.tool_call_state = state
    chat.add_message(role: :user, content: "Charge the card")
    chat.add_message(CrystalLLM::Message.new(role: :assistant, content: "",
      tool_calls: [CrystalLLM::ToolCall.new(id: "call_1", name: "charge_card")]))
    chat
  end

  def self.approved_chat(state : CrystalLLM::Chat::ToolCallState = CrystalLLM::Chat::ToolCallState.new,
                         tool = Charge) : CrystalLLM::Chat
    asking_chat(state, tool).approve("call_1")
  end
end

describe CrystalLLM::Chat do
  before_each { ChatToolCallClaimsSpec.executions.clear }

  it "waits on a call it could not claim while another process runs it" do
    chat = ChatToolCallClaimsSpec.approved_chat(ChatToolCallClaimsSpec.refusing_claims(running: true))

    chat.run_tools

    ChatToolCallClaimsSpec.executions.should be_empty
    chat.waiting?.should be_true
  end

  it "does not wait on a call it could not claim when nothing reports it running" do
    chat = ChatToolCallClaimsSpec.approved_chat(ChatToolCallClaimsSpec.refusing_claims)

    chat.run_tools

    ChatToolCallClaimsSpec.executions.should be_empty
    chat.waiting?.should be_false
  end

  it "does not wait on a call it has not tried to claim, whatever reports it running" do
    chat = ChatToolCallClaimsSpec.approved_chat(ChatToolCallClaimsSpec.refusing_claims(running: true))

    chat.waiting?.should be_false
  end

  it "leases a denied call for the configured run time while it records the denial" do
    state = ChatToolCallClaimsSpec.recording_leases
    chat = ChatToolCallClaimsSpec.asking_chat(state)
    chat.decline("call_1")

    chat.run_tools

    state.leases.should eq([{"call_1" => CrystalLLM.config.max_run_time}])
    ChatToolCallClaimsSpec.executions.should be_empty
  end

  it "leases an approved call for its tool's own run time" do
    state = ChatToolCallClaimsSpec.recording_leases
    chat = ChatToolCallClaimsSpec.approved_chat(state, ChatToolCallClaimsSpec::LongCharge)

    chat.run_tools

    state.leases.should eq([{"call_1" => 90}])
  end

  it "runs a call whose tool another process remembered as approved" do
    chat = ChatToolCallClaimsSpec.asking_chat(ChatToolCallClaimsSpec::RememberingState.new)

    chat.run_tools

    ChatToolCallClaimsSpec.executions.should eq(["charged"])
  end
end
