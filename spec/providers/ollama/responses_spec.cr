# ported from spec/ruby_llm/providers/ollama/responses_spec.rb @ ruby_llm 2.3.0
#
# The live example answers from a local server with the responses upstream
# recorded for it (see `RecordedChat`).
require "../../spec_helper"
require "../../support/recorded_chat"

describe CrystalLLM::Providers::Ollama::Responses do
  it "searches the web on the Responses protocol and continues the conversation" do
    name = "providers_ollama_responses_searches_the_web_on_the_responses_protocol_and_continues_the_conversation"
    RecordedChat.with_server(name) do |base, requests|
      CrystalLLM::Provider.register(:ollama, CrystalLLM::Providers::Ollama)
      CrystalLLM.config.ollama_api_base = "#{base}/v1"
      chat = CrystalLLM.chat(model: "gpt-oss:20b", provider: :ollama, protocol: :responses, assume_model_exists: true)
        .with_provider_tools(:web_search)

      response = chat.ask("Search the web: what is the latest stable Ruby version? Answer in one short sentence.")

      response.server_tool_calls.map(&.type).should contain("web_search_call")
      response.content.to_s.should match(/\d+\.\d+/)

      follow_up = chat.ask("Reply with only the major version number from your answer.")

      follow_up.content.to_s.should match(/\d/)
      requests.map(&.resource).should eq(%w[/v1/responses /v1/responses])
    end
  end
end
