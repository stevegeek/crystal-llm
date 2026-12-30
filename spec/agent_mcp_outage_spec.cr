# ported from spec/ruby_llm/agent_mcp_outage_spec.rb @ ruby_llm 2.3.0.
# ruby_llm stubs `provider.complete`; here the chat runs on the scripted
# provider, whose record of calls shows it was never asked. The server that
# is down is an MCP class whose transport raises a 503 MCP::Error for
# every request.
# ruby_llm's `chat_class` is its Rails model; here it is a record kept in
# memory.
# Not ported, since they read the approvals a Rails record saved with its
# tool calls (the chat itself cannot tell which tools of a server that is
# down need approval):
# - "shows and settles the questions of a chat whose MCP servers are down"
# - "approves the call of a chat whose MCP servers are down"
# - the `running?` and `pending_questions` of "reads what the chat page shows
#   while its MCP servers are down"

require "./spec_helper"
require "./support/chat_helpers"
require "./support/fake_sandbox"

module AgentMCPOutageSpec
  # What reached the server that is down.
  class_getter requests = [] of CrystalLLM::MCP::Transport::Message

  class DownTransport < CrystalLLM::MCP::Transport
    def request(message : Message, *, version : String? = nil, timeout : Float64? = nil,
                headers : Hash(String, String) = {} of String => String, &_on_notification : Message ->) : Message
      AgentMCPOutageSpec.requests << message
      raise CrystalLLM::MCP::Error.new("down", response: CrystalLLM::Transport::Response.new(status: 503))
    end

    def notify(message : Message, *, version : String? = nil) : Nil
    end

    def cancel(notification : Message, *, version : String? = nil) : Nil
    end

    def close : Nil
    end
  end

  class Linear < CrystalLLM::MCP
    transport { AgentMCPOutageSpec::DownTransport.new }
    requires_approval
  end

  class Chooser < CrystalLLM::Agent
    model "scripted-1"
    mcp AgentMCPOutageSpec::Linear
    tool_options choice: :search_issues
  end

  # A chat record kept in memory.
  class SavedChat
    include CrystalLLM::Agent::ChatRecord

    getter id : Int64
    getter model_id : String? = "scripted-1"
    getter provider : String? = "scripted"
    property protocol : String?
    @chat : CrystalLLM::Chat?

    def initialize(@id : Int64)
    end

    def self.create(*, model : String?, provider : String?, protocol : String?, assume_model_exists : Bool) : self
      new(1_i64)
    end

    def self.create!(*, model : String?, provider : String?, protocol : String?, assume_model_exists : Bool) : self
      new(1_i64)
    end

    def self.find(id : String | Int64) : self
      new(id.to_i64)
    end

    def to_llm : CrystalLLM::Chat
      @chat ||= CrystalLLM.chat(model: model_id, provider: provider)
    end

    def persisted? : Bool
      true
    end

    def assume_model_exists=(value : Bool)
    end

    def with_instructions(instructions : String?, *, append : Bool,
                          cache_until_here : Bool | Hash(String, JSON::Any), persist : Bool)
      to_llm.with_instructions(instructions, append: append, cache_until_here: cache_until_here)
    end

    def system_instructions_persisted?(instructions : Array({String, Bool | Hash(String, JSON::Any)})) : Bool
      instructions.empty?
    end
  end

  class SavedAgent < CrystalLLM::Agent
    chat_class AgentMCPOutageSpec::SavedChat
    model "scripted-1"
    mcp AgentMCPOutageSpec::Linear
    code_execution
  end

  class SavedChooser < CrystalLLM::Agent
    chat_class AgentMCPOutageSpec::SavedChat
    model "scripted-1"
    mcp AgentMCPOutageSpec::Linear
    tool_options choice: :search_issues
  end
end

describe CrystalLLM::Agent do
  before_each do
    ChatSpec.script
    CrystalLLM.config.sandbox = FakeSandbox.new
    AgentMCPOutageSpec.requests.clear
    CrystalLLM::MCP::Outages.clear
  end

  after_each { CrystalLLM::MCP::Outages.clear }

  it "says the server is down when the tool choice names one of its tools" do
    chat = AgentMCPOutageSpec::Chooser.new

    expect_raises(CrystalLLM::InvalidToolChoiceError, /search_issues.*can't be reached right now: linear/) do
      chat.ask("Find the bug")
    end
    ChatSpec::Scripted.calls.should be_empty
  end

  it "builds, creates, and finds chats without contacting their MCP servers" do
    AgentMCPOutageSpec::SavedAgent.new
    record = AgentMCPOutageSpec::SavedAgent.create!.as(AgentMCPOutageSpec::SavedChat)
    AgentMCPOutageSpec::SavedAgent.find(record.id)

    AgentMCPOutageSpec.requests.should be_empty
  end

  it "builds a chat whose tool choice names a tool of an MCP server that is down" do
    record = AgentMCPOutageSpec::SavedChooser.create!.as(AgentMCPOutageSpec::SavedChat)
    AgentMCPOutageSpec::SavedChooser.find(record.id)

    AgentMCPOutageSpec.requests.should be_empty
  end

  it "reads its own tools while its MCP servers are down" do
    chat = AgentMCPOutageSpec::SavedAgent.new.chat

    chat.tools["run_code"].should be_a(CrystalLLM::CodeExecution)
  end
end
