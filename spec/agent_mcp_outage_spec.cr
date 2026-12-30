# ported from spec/ruby_llm/agent_mcp_outage_spec.rb @ ruby_llm 2.3.0.
# ruby_llm stubs `provider.complete`; here the chat runs on the scripted
# provider, whose record of calls shows it was never asked. The server that
# is down is an MCP class whose transport raises a 503 MCP::Error for
# every request.
# Not ported (each needs the Rails integration: `chat_class`, `create!`,
# `find`, persisted tool calls):
# - "builds, creates, and finds chats without contacting their MCP servers"
# - "builds a chat whose tool choice names a tool of an MCP server that is
#   down"
# - "shows and settles the questions of a chat whose MCP servers are down"
# - "approves the call of a chat whose MCP servers are down"
# - "reads what the chat page shows while its MCP servers are down"

require "./spec_helper"
require "./support/chat_helpers"

module AgentMCPOutageSpec
  class DownTransport < CrystalLLM::MCP::Transport
    def request(message : Message, *, version : String? = nil, timeout : Float64? = nil,
                headers : Hash(String, String) = {} of String => String, &_on_notification : Message ->) : Message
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
end

describe CrystalLLM::Agent do
  before_each do
    ChatSpec.script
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
end
