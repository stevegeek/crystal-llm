# ported from spec/ruby_llm/agent_provider_tools_spec.rb @ ruby_llm 2.3.0.
# Every upstream example is ported.

require "./spec_helper"

module AgentProviderToolsSpec
  class SearchingAgent < CrystalLLM::Agent
    model "claude-haiku-4-5", provider: :anthropic
    provider_tools { {web_search: {max_uses: 2}} }
  end
end

describe CrystalLLM::Agent do
  before_each do
    CrystalLLM::Provider.register(:anthropic, CrystalLLM::Providers::Anthropic)
    CrystalLLM.config.anthropic_api_key = "test"
  end

  it "takes a Hash of aliases and options from a provider_tools block" do
    AgentProviderToolsSpec::SearchingAgent.chat.provider_tools
      .should eq([JSON.parse(%({"name": "web_search", "options": {"max_uses": 2}})).as_h])
  end
end
